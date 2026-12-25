// LiveScreen.swift — keeps a copy of an Amiga screen up to date while moving as
// few pixels as possible, with the HASH and SHOT every agent since 0.5 has.
//
// HASH is FNV-1a over exactly the bytes SHOT sends. So the Mac can compute it
// for its own copy, whole or for any rows, and has to ask only what the Amiga's
// is. An unchanged screen costs one HASH, as before. After a change it tries,
// one step per look, until both sums agree:
//   1. the rows that changed last time: a cursor, a line being typed, a clock;
//   2. halving the screen by HASH until the changed rows are found, as long as
//      the measured times say that asking is cheaper than fetching;
//   3. the whole screen.
// Where the sum of the whole screen takes long, a look asks for one strip of it
// only. The agent serves one request at a time, so a key pressed meanwhile waits
// for a strip and not for the screen.
// A screen that changes while it is being looked at is just another change: the
// next look finds the sums still differ.

import Foundation

/// A SHOT reply as it came: undecoded, because HASH covers these bytes.
public struct RawShot: Equatable, Sendable {
    public let format: UInt8, flags: UInt8
    public let width: Int
    public internal(set) var height: Int
    var palette: [UInt8]
    var pixels: [UInt8]

    var rowBytes: Int { format == 1 ? width : width * 3 }

    init(format: UInt8, flags: UInt8, width: Int, height: Int, palette: [UInt8], pixels: [UInt8]) {
        self.format = format; self.flags = flags; self.width = width; self.height = height
        self.palette = palette; self.pixels = pixels
    }

    init(reply: Data) throws {
        let b = [UInt8](reply)
        guard b.count >= 8 else { throw AmigaWireError.unreachable("short SHOT reply") }
        guard b[0] == 1 || b[0] == 2 else { throw AmigaWireError.unreachable("unknown SHOT format \(b[0])") }
        func word(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        let start = 8 + (b[0] == 1 ? word(6) * 3 : 0)
        let count = word(2) * word(4) * (b[0] == 1 ? 1 : 3)
        guard b.count >= start + count else { throw AmigaWireError.unreachable("truncated SHOT") }
        self.init(format: b[0], flags: b[1], width: word(2), height: word(4),
                  palette: Array(b[8..<start]), pixels: Array(b[start..<(start + count)]))
    }

    public func decoded() -> AmigaScreenshot {
        let rgba: [UInt8]
        if format == 1 {
            let colours = stride(from: 0, to: palette.count, by: 3).map { Array(palette[$0..<($0 + 3)]) }
            rgba = pixels.withUnsafeBufferPointer { AmigaPixels.rgba($0, palette: colours, width: width, flags: flags) }
        } else {
            rgba = [UInt8](unsafeUninitializedCapacity: width * height * 4) { out, n in
                pixels.withUnsafeBufferPointer { p in
                    for i in 0..<(width * height) {
                        out[i * 4] = p[i * 3]; out[i * 4 + 1] = p[i * 3 + 1]
                        out[i * 4 + 2] = p[i * 3 + 2]; out[i * 4 + 3] = 255
                    }
                }
                n = width * height * 4
            }
        }
        return AmigaScreenshot(width: width, height: height, rgba: rgba)
    }

    /// What HASH answers for these rows. `start` continues from the sum of the
    /// rows above.
    func hash(_ rows: Range<Int>, from start: UInt32 = 2_166_136_261) -> UInt32 {
        pixels.withUnsafeBufferPointer { p in
            var sum = start
            for i in (rows.lowerBound * rowBytes)..<(rows.upperBound * rowBytes) {
                sum = (sum ^ UInt32(p[i])) &* 16_777_619
            }
            return sum
        }
    }

    /// Put `part` in at `row`; returns the rows that differed. Nil if it is not
    /// a piece of this screen.
    mutating func patch(_ part: RawShot, at row: Int) -> Range<Int>? {
        guard part.format == format, part.flags == flags, part.width == width,
              part.palette.count == palette.count, row + part.height <= height else { return nil }
        let changed = part.changes(from: self, at: row)
        palette = part.palette
        pixels.replaceSubrange((row * rowBytes)..<((row + part.height) * rowBytes), with: part.pixels)
        return changed
    }

    /// First to last row that differs from `old`, whose rows start at `row`.
    func changes(from old: RawShot, at row: Int = 0) -> Range<Int> {
        let n = rowBytes
        return pixels.withUnsafeBytes { a in
            old.pixels.withUnsafeBytes { b in
                func differs(_ y: Int) -> Bool {
                    memcmp(a.baseAddress! + y * n, b.baseAddress! + (row + y) * n, n) != 0
                }
                guard n > 0, let first = (0..<height).first(where: differs),
                      let last = (0..<height).last(where: differs) else { return row..<row }
                return (row + first)..<(row + last + 1)
            }
        }
    }
}

public actor LiveScreen {
    public struct Update: Sendable {
        public let image: AmigaScreenshot
        /// Rows fetched for it, all of them or some.
        public let rows: Int
        public let seconds: Double
        /// More has changed: worth looking again right away.
        public let more: Bool
    }

    /// Nil rows: the whole screen.
    typealias Ask<T> = @Sendable (_ screen: Int, _ rows: Range<Int>?) async throws -> T
    private let askHash: Ask<UInt32>, askShot: Ask<RawShot>
    private let now: @Sendable () -> Double

    private var held: RawShot?
    private var sum: UInt32 = 0             // of `held`
    private var polled: UInt32?
    /// The agent's sum has matched ours at least once, so ours means something.
    private var trusted = false
    /// Small areas that changed lately, the latest first.
    private struct Spot { var rows: Range<Int>, alone = 0 }
    private var spots: [Spot] = []
    private var recent: Range<Int>? { spots.first?.rows }
    private var typing = false
    /// The first row of the next strip; 0 between two rounds.
    private var strip = 0
    private enum Step { case recent, search, whole }
    private var next = Step.recent

    /// The Amiga's sum after a fetch that did not explain it all: the next look
    /// goes on from there.
    private var pending: UInt32?

    // Measured, in seconds: the quickest request of all, and the whole screen.
    private var probed = false
    private var perRequest = Double.infinity, wholeHash = 0.0, wholeShot = 0.0

    public init(client: AmigaClient) {
        // Through the lane: while an upload runs, a look waits for a gap in it.
        self.init(hash: { screen, rows in
                      try await Lane.of(client).turn { try await client.regionHash(screen: screen, rows: rows) }
                  },
                  shot: { screen, rows in
                      try await Lane.of(client).turn { try await client.rawShot(screen: screen, rows: rows) }
                  },
                  now: { ProcessInfo.processInfo.systemUptime })
    }

    init(hash: @escaping Ask<UInt32>, shot: @escaping Ask<RawShot>, now: @escaping @Sendable () -> Double) {
        askHash = hash; askShot = shot; self.now = now
    }

    /// Start over with a whole picture: another screen, or a refresh by hand.
    public func reset() { held = nil; strip = 0 }

    /// In the middle of a round of strips: the next look should follow soon.
    public var midway: Bool { strip > 0 }

    /// How long to rest between looks: the Amiga stands still while its screen
    /// is read, so one that takes long over it is asked a little less often.
    public var pause: Double { min(max(0.5, wholeHash), 1) }

    /// After typing: fetch the line typed in without asking first, which takes
    /// one small request. Nil if nothing changed there or no line is known.
    /// Places that keep changing by themselves, a clock say, are left out.
    public func glance(at screen: Int = 0) async throws -> Update? {
        guard trusted, pending == nil, let height = held?.height else { return nil }
        typing = true
        let began = now()
        var moved = 0
        // First where only typing has changed anything so far.
        let quiet = spots.filter { $0.alone < 3 && $0.rows.count * 4 <= height }.sorted { $0.alone < $1.alone }
        for spot in quiet.prefix(2) where moved == 0 {
            let rows = spot.rows
            let near = max(0, rows.lowerBound - 10)..<min(height, rows.upperBound + 10)   // Return: the next line
            do {
                guard let changed = try await fetch(screen, near) else { reset(); return nil }
                if !changed.isEmpty { moved = near.count }
            } catch AmigaWireError.refused { return nil }
        }
        guard moved > 0, let held else { return nil }
        return Update(image: held.decoded(), rows: moved, seconds: now() - began, more: false)
    }

    /// Look once. Nil if nothing has changed. `typing`: a change is probably
    /// the user's doing.
    public func look(at screen: Int = 0, typing: Bool = false) async throws -> Update? {
        let began = now()
        self.typing = typing
        guard held != nil else { return try await whole(screen, began) }
        if trusted, wholeHash > 0.25 || midway { return try await nextStrip(screen, began) }
        let theirs: UInt32
        if let pending { theirs = pending } else { theirs = try await hash(screen, nil) }
        pending = nil
        guard held != nil else { return nil }           // reset meanwhile
        if theirs == sum { trusted = true; next = .recent; return nil }
        if !trusted, let mine = held, mine.height > 16 {
            // Something on it may never rest, so an edge that agrees will do.
            for rows in [0..<8, (mine.height - 8)..<mine.height] where !trusted {
                trusted = try await hash(screen, rows) == mine.hash(rows)
            }
        }
        guard trusted else {
            defer { polled = theirs }
            return theirs == polled ? nil : try await whole(screen, began)
        }
        do {
            if let update = try await part(screen, theirs, began) { return update }
        } catch AmigaWireError.refused {}               // rows a smaller screen doesn't have
        return try await whole(screen, began)
    }

    private func nextStrip(_ screen: Int, _ began: Double) async throws -> Update? {
        guard let mine = held else { return nil }
        pending = nil
        let perRow = max(wholeHash - perRequest, 0) / Double(mine.height)
        let size = perRow > 0 ? max(8, Int(min(max(0.12 - perRequest, 0) / perRow, Double(mine.height)))) : mine.height
        let rows = strip..<min(strip + size, mine.height)
        do {
            let t = now()
            let theirs = try await hash(screen, rows)
            let took = now() - t
            guard held != nil else { return nil }       // reset meanwhile
            // The Amiga may be busier now than before, or less so.
            let all = perRequest + (took - perRequest) * Double(mine.height) / Double(rows.count)
            wholeHash += (all - wholeHash) * 0.2
            strip = rows.upperBound < mine.height ? rows.upperBound : 0
            if theirs == mine.hash(rows) { return nil }
            var moved = 0
            if let known = spots.first(where: { rows.contains($0.rows.lowerBound) && rows.upperBound >= $0.rows.upperBound })?.rows,
               known.count * 2 <= rows.count {
                guard try await fetch(screen, known) != nil else { return try await whole(screen, began) }
                moved = known.count
            }
            if held?.hash(rows) != theirs {
                guard try await fetch(screen, rows) != nil else { return try await whole(screen, began) }
                moved += rows.count
            }
            guard let held else { return nil }
            return Update(image: held.decoded(), rows: min(moved, held.height - 1), seconds: now() - began, more: false)
        } catch AmigaWireError.refused {                // a smaller screen
            return try await whole(screen, began)
        }
    }

    /// Remember where something changed.
    private func note(_ rows: Range<Int>) {
        guard let height = held?.height, !rows.isEmpty else { return }
        var spot = Spot(rows: rows)
        if let i = spots.firstIndex(where: { $0.rows.lowerBound <= rows.upperBound && rows.lowerBound <= $0.rows.upperBound }) {
            spot.alone = spots[i].alone
            let both = min(spots[i].rows.lowerBound, rows.lowerBound)..<max(spots[i].rows.upperBound, rows.upperBound)
            // The hands of a clock move about in one area; a line typed in moves on.
            if spot.alone >= 2, both.count * 8 <= height { spot.rows = both }
            spots.remove(at: i)
        }
        if !typing { spot.alone += 1 }
        spots.insert(spot, at: 0)
        if spots.count > 4 { spots.removeLast() }
    }

    private func whole(_ screen: Int, _ began: Double) async throws -> Update {
        let old = held
        let t = now()
        let new = try await askShot(screen, nil)
        wholeShot = now() - t
        perRequest = min(perRequest, wholeShot)
        pending = nil
        strip = 0
        held = new
        if let old, old.format == new.format, old.width == new.width, old.height == new.height {
            note(new.changes(from: old))
        } else {
            spots = []
        }
        sum = new.hash(0..<new.height)
        next = .recent
        return Update(image: new.decoded(), rows: new.height, seconds: now() - began, more: false)
    }

    /// Fetch only some rows; nil if the whole screen is the better choice.
    private func part(_ screen: Int, _ theirs: UInt32, _ began: Double) async throws -> Update? {
        guard let height = held?.height else { return nil }
        if next == .recent {
            next = .search
            if let rows = recent, !rows.isEmpty, rows.count * 4 <= height {      // a guess has to be cheap
                guard let changed = try await fetch(screen, rows) else { return nil }
                if !changed.isEmpty { return update(rows, theirs, began) }
            }
        }
        guard next == .search else { return nil }
        next = .whole
        guard let rows = try await search(screen, theirs), rows.count * 4 <= height * 3,
              try await fetch(screen, rows) != nil else { return nil }
        return update(rows, theirs, began)
    }

    private func update(_ rows: Range<Int>, _ theirs: UInt32, _ began: Double) -> Update? {
        guard let held else { return nil }
        if sum == theirs { next = .recent } else { pending = theirs }
        return Update(image: held.decoded(), rows: rows.count, seconds: now() - began, more: sum != theirs)
    }

    /// Returns the rows that turned out different, nil if this is another screen.
    private func fetch(_ screen: Int, _ rows: Range<Int>) async throws -> Range<Int>? {
        let t = now()
        let part = try await askShot(screen, rows)
        perRequest = min(perRequest, now() - t)
        guard part.height == rows.count, let changed = held?.patch(part, at: rows.lowerBound),
              let held else { return nil }
        sum = held.hash(0..<held.height)
        note(changed)
        return changed
    }

    /// Narrow down the changed rows. `theirs` is the sum of the whole screen.
    private func search(_ screen: Int, _ theirs: UInt32) async throws -> Range<Int>? {
        guard let mine = held else { return nil }
        if !probed {                                    // what does asking cost at all?
            _ = try await hash(screen, 0..<1)
            probed = true
        }
        var lo = 0, hi = mine.height
        var known: UInt32? = theirs                     // the Amiga's sum of lo..<hi
        func pays(_ rows: Int) -> Bool {
            let part = Double(rows) / Double(mine.height)
            let ask = perRequest + part * (wholeHash - perRequest), fetch = part * (wholeShot - perRequest)
            return rows >= 4 && ask < fetch / 2
        }
        func same(_ rows: Range<Int>) async throws -> Bool {
            try await hash(screen, rows) == mine.hash(rows)
        }
        while pays((hi - lo) / 2) {
            let mid = lo + (hi - lo) / 2, quarter = (hi - lo) / 4
            let top = try await hash(screen, lo..<mid)
            if top == mine.hash(lo..<mid) {
                (lo, known) = (mid, nil)                // so it is below
                continue
            }
            // With both sums of the Amiga's, the lower half needs no question.
            let below: Bool
            if let known { below = mine.hash(mid..<hi, from: top) == known }
            else { below = try await same(mid..<hi) }
            if below {
                (hi, known) = (mid, top)
                continue
            }
            // The change crosses the middle: take off what is unchanged outside.
            guard pays(quarter) else { break }
            let (a, b) = (lo + quarter, hi - quarter)
            let above = try await same(lo..<a), under = try await same(b..<hi)
            guard above || under else { break }
            if above { lo = a }
            if under { hi = b }
            known = nil
        }
        return lo..<hi
    }

    private func hash(_ screen: Int, _ rows: Range<Int>?) async throws -> UInt32 {
        let t = now()
        let sum = try await askHash(screen, rows)
        let took = now() - t
        if rows == nil { wholeHash = took }
        perRequest = min(perRequest, took)
        return sum
    }
}

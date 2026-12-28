import Foundation

/// How far a row of files has come, counted in bytes so that one large file
/// among small ones does not make the bar jump.
public struct TransferMeter: Sendable, Equatable {
    public let sizes: [Int]
    private let before: [Int]
    public let total: Int

    public init(sizes: [Int]) {
        self.sizes = sizes.map { max(0, $0) }
        var sum = 0, before: [Int] = []
        for s in self.sizes { before.append(sum); sum += s }
        self.before = before
        total = sum
    }

    /// 0…1 for the whole row while file `index` is at `part` (0…1). A row of
    /// empty files counts by files.
    public func fraction(file index: Int, part: Double) -> Double {
        guard !sizes.isEmpty else { return 1 }
        let i = min(max(0, index), sizes.count - 1), p = min(max(0, part), 1)
        guard total > 0 else { return (Double(i) + p) / Double(sizes.count) }
        return min(1, (Double(before[i]) + Double(sizes[i]) * p) / Double(total))
    }
}

/// What a window shows about a running transfer.
public struct TransferNote: Equatable, Sendable {
    public var label: String
    /// 0…1 over everything that is to be transferred.
    public var fraction: Double
    /// Cancel was asked for; the piece on its way is still finished.
    public var stopping = false

    public init(label: String, fraction: Double = 0) {
        self.label = label; self.fraction = fraction
    }

    public var percent: Int { Int((min(max(0, fraction), 1) * 100).rounded(.down)) }
}

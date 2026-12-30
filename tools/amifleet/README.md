# amifleet

An Apple-Remote-Desktop-style console for every Amiga on your LAN. A native
macOS/SwiftUI app that speaks the amimcp wire protocol
([`PROTOCOL.md`](../../PROTOCOL.md)) **directly** — no MCP server, no Python,
no LLM in the loop. Dressed like Workbench 3 because of course it is — or like
Workbench 1.2, or as a plain macOS app (**Settings**, ⌘,).
In English and German.

![the fleet board](docs/board.png)

> **New here?** The [**User Guide**](docs/GUIDE.md) covers install, connecting
> your Amigas, the live screen, security and troubleshooting. This README is
> the developer/build side.

## What it does

- **Fleet board** — one beveled tile per machine, polled every 5 s: online
  light, latency, agent version, CPU, Kickstart, Chip/Fast RAM with fill bars,
  uptime and a curve of the CPU load (agent 0.18+; can be switched off in Settings). A machine that drops offline keeps
  showing its last good report, greyed. If you like, macOS notifies you when an Amiga stops
  answering and when it is back (Settings, off by default).
- **Scan LAN** — asks the network who is there and adds every agent that answers,
  on whatever port it listens, under the name the Amiga has (agent 0.22+). For
  older agents it then tries port 7846 on every address of this Mac's /24(s).
- **A new address** — an Amiga on DHCP may come back under another address. When a
  machine stops answering, amifleet asks the network every half minute; if exactly
  one agent proves that it holds the token of that entry, on the entry's port, the
  entry gets the new address. The token is not sent for this. Needs agent 0.22 and
  a token; two Amigas sharing one token are left alone.
- **Report** — the full `INFO` report and the drives, with how full they are.
- **Shell** — runs AmigaDOS commands through `EXEC` and shows the return code and captured output.
- **Live screen** ("Screen") — the machine's frontmost screen (or one behind it, view only), refreshed the way
  the protocol intends: poll the cheap `HASH` twice a second (no pixels move)
  and pull pixels with `SHOT` only when the checksum changes: just the changed
  rows where they can be found quicker than the whole screen is fetched. Where the
  checksum of the whole screen is slow, it is asked for in strips, so that keys and
  clicks get through in between. Mouse clicks and the
  keyboard are forwarded through `INPUT`, mapped from the fitted image back to
  real Amiga screen pixels: drags and right-button menus included, by deltas for
  SDL programs if **Game mouse** is on. **Inspect** drives gadgets, text fields and
  menus by name. Chunky pixels are shown unscaled — no smoothing.
  Universal: works on any screen, even a Guru. A whole 1080p RTG frame is a
  multi-megabyte, multi-second fetch on a real 68060; the header shows the fetch
  time so slowness is visible, not mysterious.
  During an upload to the same Amiga, picture and input take their turns
  between its pieces, so that no key is lost, and the view says that an upload is running.
- **Files** — browse the drives, copy files both ways and edit text files such as `S:Startup-Sequence`,
  with a backup copy and a check of what was written; follow a log as it grows. Deleting asks first,
  and a name too long for the older file systems is caught before it is cut off. The list selects,
  sorts and takes the keyboard like one in the Finder; rename, new drawer, and several files at once.
  A large upload takes the place of the old file only once it has arrived whole.
  Uploads and downloads show a bar and can be cancelled; a cancelled one leaves nothing half-done
  on the Amiga or the Mac.
- **Reserving**: reserve an Amiga for this Mac or queue for it, so that other clients of the agent
  take turns with amifleet (agent 0.17).
- **Clipboard**: copy text between the Mac's clipboard and the Amiga's, only when you ask (agent 0.20).
- **ARexx, tasks, drives** — write, run and keep ARexx scripts; see tasks and set
  their priority; disks and partitions in the report.
- **Boot sequence** — the startup files as a tree, in the order they run.
- **Backup** — drawers such as `S:`, `DEVS:` and `ENVARC:` copied to the Mac, one dated state per run;
  only what changed is fetched again, and each state shows what is new, changed or gone. Single
  files or a whole state can be put back, a schedule backs up daily or weekly while amifleet is open,
  and a limit keeps only the newest states.
- **Last crash** — the alert the Amiga kept over its reset, in words, and how memory and
  tasks stood in the minutes before, if the agent was told to write that down (agent 0.19).
- **Packages** — what amipkg has installed, with files and available updates.
- **VNC** — a real, smooth remote desktop via an embedded RFB client (no macOS
  Screen Sharing, which can't complete a session with AmiVNC's 2001-era RFB).
  It speaks RFB 3.3 straight to [AmiVNC](http://aminet.net/comm/tcp/AmiVNC.lha)
  on the Amiga: VNC-DES auth, incremental updates, live mouse + keyboard. If
  AmiVNC isn't installed, the window offers to install it with `amipkg install
  amivnc` on request. Needs a standard Intuition/RTG screen (planar or
  8/16/32-bit RTG); for anything else, use **Screen** above. The AmiVNC that
  amipkg installs also needs an FPU, so on an Amiga without one the window
  warns before it installs or starts it. amifleet gives
  each Amiga a VNC password of its own and keeps it in the keychain. AmiVNC
  keeps running after the window closes, and anybody in your network can reach
  its port, so this password is all that guards it.

## Run it

```
swift run          # from tools/amifleet
```

## Connecting to your fleet

**There is nothing else to install — amifleet is not the MCP server.** It talks
the amiagent wire protocol straight over TCP, so all you need is `amiagent`
running on each Amiga (`amiagent TOKEN=yoursecret`, port 7846). The MCP server
in this repo (`server/`) is a *separate* thing, only for letting an LLM drive a
machine; a person using amifleet never touches it.

A fresh launch starts empty. Two ways in:

- **Scan my network** — asks this Mac's network(s) who is there (agent 0.22+, any
  port) and then tries port 7846 on every address for older agents. It adds every
  one it finds (including token-protected ones). You give it the
  token your agents use so it can talk to them.
- **Add a machine…** — type a host, port and token by hand (for a machine on
  another subnet, or reached through a port-forward like a local FS-UAE).

Machines persist in `UserDefaults`, their tokens in the macOS login keychain
(tokens saved by older versions are moved there on first launch). A rebuilt,
unsigned binary counts as a different program, so macOS may ask once for access
to the saved tokens. Right-click a tile to **Edit…** its token or **Remove** it. Everything is plain TCP request/response, so it works against
any `amiagent` 0.1.1+ — the live screen needs 0.5.0+ for `HASH`, and RTG
capture needs a `cybergraphics.library` screen.

## Version

`Info.plist` holds the version and build number shown under **About amifleet**;
`package.sh` reads them from there. Raise both for a release. SwiftPM does not
notice a change to that file alone: run `swift package clean` before `swift run`.

## Build a signed release

`package.sh` builds `amifleet.app` — a universal (arm64 + x86_64) binary with
the icon, signed with a Developer ID and hardened runtime:

```
./package.sh                        # build + Developer ID sign + verify
./package.sh --dmg                  # ... and a DMG, not notarized
./package.sh --notarize <profile>   # ... then notarize, staple, and make a DMG
```

A fork sets its own certificate and bundle id through `IDENTITY` and `BUNDLE_ID`;
`IDENTITY=-` signs ad hoc, without a certificate.

Notarization needs an Apple notary credential stored once as a keychain
profile (either form works):

```
xcrun notarytool store-credentials amifleet-notary \
    --apple-id you@example.com --team-id Y38P2BJ4DM --password <app-specific-pw>
# or an App Store Connect API key:
xcrun notarytool store-credentials amifleet-notary \
    --key AuthKey_XXXX.p8 --key-id XXXX --issuer <issuer-uuid>
```

The icon is rendered from `icon/makeicon.swift` (CoreGraphics, no deps);
`icon/icon-1024.png` is the committed master `package.sh` slices into the
`.icns`.

## How it's built

- `AmigaKit/AmigaWire.swift` — the protocol as a standalone library, on
  blocking BSD sockets (one request per connection, AUTH-then-command,
  big-endian framing) with async wrappers. Shared by the GUI and the test CLI.
- `AmigaKit/AgentCommands.swift` — BREAK/ABANDON, REBOOT, LEASES with AS, CLAIM and RELEASE,
  PUTRANGE, HAM/EHB.
  The agent serves one connection at a time and accepts nothing while it waits
  for an EXEC, so the shell waits 5 s at most and then follows the command
  through its capture file in `T:`.
- `AmigaKit/Busy.swift` — an agent from 0.21 keeps a request while it waits for an
  EXEC or a script; if a PING is still answered, a request that only reads is asked
  again until its answer comes, and the windows show that the Amiga is busy.
- `AmigaKit/RemoteInput.swift` — gestures as `INPUT SCRIPT`, the ordered input queue,
  `UIACT settext`, `MENUS`.
- `AmigaKit/SystemTools.swift` — tasks (`TASKLIST`/`TASKPRI` on the agent's ARexx port,
  asked piecemeal because its reply is capped at 1 KB) and `DEVICES`.
- `AmigaKit/BootPlan.swift` — reads the startup scripts and follows what they call.
- `AmigaKit/Packages.swift` — reads the receipts of the package manager amipkg.
- `AmigaKit/Outage.swift` — when silence counts as an outage, for the notifications.
- `AmigaKit/AmigaLoad.swift` — uptime and CPU load from `LOAD`, with the last five minutes.
- `AmigaKit/FillLevels.swift` — installed memory and drive fill levels, from the output
  of `Avail` and `Info`.
- `AmigaKit/FileTail.swift` — follows a growing file with `GETRANGE`: a 65-byte probe
  while it is idle, and a comparison with what was read before to notice a new file.
- `AmigaKit/TextFiles.swift` — load and save text files: charset, line ends, backup,
  read-back check, protection bits. `TextEditorView.swift` is the window.
- `AmigaKit/AmigaText.swift` — Latin-1 in both directions; the wire is not UTF-8.
- `AmigaKit/TLSTransport.swift` — optional TLS (plain port + 1) with a pinned
  certificate. Plain is used only for an agent that never answered over TLS.
- `AmigaKit/MachineStore.swift` — the saved list, with tokens in the keychain.
- `AmigaKit/Language.swift` — English and German, written side by side where they
  are used: `t("Refresh", "Aktualisieren")`. Rare protocol errors stay English.
- `amifleet/Theme.swift` — the three looks. Views ask the environment's theme for
  a role (`text`, `card`), never for a colour, and for fonts and text widths, which
  grow with the text size (`font()`, `wide()`). `WindowBar` is the bar at the top of a
  window: a drag bar on a Workbench, the window's toolbar on macOS. `wholeText()`
  makes a line that may be cut short readable in full.
- `amifleet/Models.swift` — the `Fleet` store: polling and discovery.
- `amifleet/{FleetView,DetailView,ScreenView}.swift` — the three window kinds.
  `ScreenView` drops to an AppKit `NSView` to catch raw mouse and key events
  and translate macOS keycodes to Amiga rawkeys.

## Wording of buttons and menu entries

An entry ends in an ellipsis (`…`) when it asks for something more before it acts: a
name, a file or folder to choose, or a confirmation. That includes everything that
deletes, replaces or restarts, since each of those asks first. An entry that acts at
once or only opens a window has none (*Files*, *Copy Path*, *Refresh*). The buttons
inside a confirmation name the action and have none either (*Delete*, *Replace*).
A text that reports something still going on may end in one (*Scanning…*).

## Tests

`swift test` covers the text encoding, TLS pinning and fallback, and token
storage. It needs Xcode, `python3` and `openssl`, but no Amiga; one test briefly
creates and deletes an item in your login keychain.

## Testing the input path

`amitest` is a headless harness that drives the **exact same `AmigaKit` code**
the GUI's screen window calls, so the click/type/rawkey path can be verified
against real hardware without automating the GUI:

```
swift run amitest <host> [token]              # full input self-test
swift run amitest <host> [token] shot out.ppm # just grab a frame
```

The self-test opens a shell window on the Amiga, clicks to focus it, types an
`Echo "<marker>"` and presses Return — so a screenshot of the machine shows the
marker echoed back if every step worked. Verified on all three fleet machines
(real A4000, PiStorm/Emu68, FS-UAE): the marker appears in each shell.

This is a client, not a server: it holds no state on the Amiga and can't do
anything a shell couldn't. Same trust model as the rest of amimcp — keep it on
a LAN you trust and give every agent a token.

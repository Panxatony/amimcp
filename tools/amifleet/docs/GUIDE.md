# amifleet — User Guide

amifleet is a Mac console for the Amigas on your network — an Apple-Remote-
Desktop for classic Amigas. It shows every machine as a tile, lets you pull a
system report, run AmigaDOS commands, and open a live view of a machine's
screen that you can click and type into.

It connects **directly** to the `amiagent` daemon on each Amiga. There is no
server to install and nothing to configure on the Mac beyond pointing it at
your machines.

---

## 1. What you need

- **A Mac running macOS 13 (Ventura) or later.**
- **`amiagent` running on each Amiga** you want to reach — the small daemon
  from the [amimcp release](https://github.com/thomas-luebker/amimcp/releases/latest).
  Any version works for the board and shell; the live screen needs 0.5.0+, and
  a colour/RTG capture needs a `cybergraphics.library` (Picasso96 / CyberGraphX)
  screen. amiagent runs on any Amiga with OS 2.04+ and a TCP/IP stack.

> **amifleet is not the MCP server.** The `server/` part of amimcp exists only
> so an AI assistant can drive an Amiga. As a person using amifleet you never
> touch it — the app speaks the amiagent protocol itself.

---

## 2. Install

1. Open the `amifleet-x.y.z.dmg` and drag **amifleet** to your **Applications**
   folder.
2. Launch it from Applications. Because the app is signed and notarised by its
   developer, macOS opens it normally.
   - *If the release notes say it is not notarised,* macOS blocks the first
     launch. Close the message, open **System Settings → Privacy & Security**,
     scroll down and click **Open Anyway** (up to macOS 14, right-click the app and
     choose **Open** instead). You only do this once.

---

## 3. Prepare your Amigas

On each Amiga, start the agent from a Shell with a shared secret token:

```
amiagent TOKEN=pickasecret
```

It listens on port **7846** and waits. To start it automatically at boot, add
this to `S:User-Startup`, **after** your TCP/IP stack comes up:

```
run >NIL: <path-to>/amiagent TOKEN=pickasecret QUIET
```

Use the **same token** on every machine and it is one field to fill in on the
Mac. (You *can* run without a token, but then anything on your network can run
any command on that Amiga — don't, unless it is a throwaway emulator.)

---

## 4. Connect to your fleet

The first launch is empty:

![The empty first-run state](onboarding.png)

Two ways to add machines:

- **Scan my network** — asks your Mac's own local network who is there. Agents
  from 0.22 answer, on whatever port they listen, and are added under the name
  the Amiga has. For older agents amifleet then tries port 7846 on every address.
  Token-protected agents are found too. Enter the token your agents use so
  amifleet can talk to them.

An Amiga that gets its address by DHCP may come back under another one. When a
machine stops answering, amifleet asks the network every half minute. If exactly
one agent proves that it holds the token of that entry, on the entry's port, the
entry gets the new address by itself. The token is not sent for this: the agent
signs its answer with it. This needs agent 0.22 and an entry with a token; if two
Amigas share a token, amifleet changes nothing. An agent started with
`NODISCOVER` does not answer.
- **Add a machine…** — type a name, host/IP, port and token by hand. Use this
  for a machine on a different subnet, or one reached through a port-forward
  (for example a local FS-UAE mapped to `127.0.0.1`).

Your list is saved between launches. Right-click any tile to **Edit…** its
token or **Remove…** it. Removing asks first: it deletes the token from the
keychain and empties the windows that are open for that Amiga.

---

## 5. The fleet board

![The fleet board](board.png)

Each tile polls its machine every few seconds and shows:

- a **status light** — green when the agent answers, red when it doesn't;
- **round-trip latency** in milliseconds;
- the **agent version**, **CPU** and **Kickstart**, and **free Chip / Fast RAM**,
  with a bar for how much is in use. Bars turn amber from 90 % and red from 97 %;
- with agent 0.18 or later, the **uptime** since the last start and the **CPU load**
  as a curve over the last five minutes. **Report** shows it larger. The agent measures
  only while amifleet asks and counts its own work, such as reading the screen.
  You can switch the CPU load off in **Settings**.

A machine that goes offline keeps its last-known details (greyed) and shows why
it can't be reached — `Host is down`, `connect timeout`, and so on — so you can
tell "switched off" from "wrong token" at a glance.

Every tile has buttons for **Screen** (the live view), **Files**, **Shell** and
**Tasks**. Right-click the tile for **Report**, **Boot sequence**, **Last crash**, **Backup**, **Packages**,
**VNC** and **ARexx**. **Refresh**
in the toolbar re-polls everything now.

Click a tile to select it; the arrow keys move the selection and Return opens the
screen. The **Amiga** menu in the menu bar has everything the tile's buttons and its
right-click menu have, for the selected machine (with a single machine there is nothing
to select): ⌘1 to ⌘4 open Screen, Files, Shell and Tasks, ⌘I the report, ⌘B the backup,
⌘E edits the machine.

From the keyboard: **⌘N** adds a machine, **⌘R** refreshes the board, the report, the
task list, the packages and the boot sequence, **⌘F** jumps to the filter in Tasks and
Packages, **⌘S** saves in the editor and the ARexx window. In the dialogs Return
confirms and Esc cancels. **Help ▸ amifleet Guide** opens this guide. The token field
hides what you type; tick **Show** to check it.

**Clipboard** in the Screen window carries text between the Mac's clipboard and the
Amiga's (agent 0.20+). **⌘V** in the window puts what you copied on the Mac onto the
Amiga's clipboard and pastes it there with Right Amiga-V; **⌘C** copies on the Amiga
with Right Amiga-C and fetches the text to the Mac. The **Clipboard** menu has both,
and each also without the key press on the Amiga. It happens only when you ask, so a
password you copied on the Mac never reaches an Amiga by itself. Typographic quotes
and dashes become plain ones; a character the Amiga has no sign for is reported and
nothing is sent. Up to 8000 characters go in one piece.

**VNC** starts AmiVNC on the Amiga with a password that amifleet makes up for that
Amiga and keeps in the keychain. AmiVNC goes on running after you close the window.
On an Amiga whose agent reports no FPU the window asks first: the AmiVNC that amipkg
installs needs one.
Files dropped on the VNC picture go to the drawer under the pointer, and amifleet
asks before it replaces one there.

**Files** on a tile browses the Amiga's drives; **Volumes** lists them all, the RAM
Disk included, or type a path such as `RAM:` and press Return. ✎ or a double-click opens a text
file (up to 1 MB) in the editor; the startup scripts are in `S:`. ⌘S saves. Before the first save the version you opened is
copied to `NAME.amifleet` beside the file, and what was written is read back and
compared. If someone changed the file meanwhile, amifleet asks before overwriting.

To copy files to the Amiga, open the drawer they should go to and click **Upload…**, or
drag them there from the Finder. amifleet asks before it replaces a file. Folders
cannot be uploaded. ⤓ saves a file to the Mac, or drag it to the Finder.

While files travel, a bar shows how far all of them together have come, counted in
bytes, with **Cancel** beside it. The same bar appears over the VNC picture for files
dropped there. Cancel takes hold after the piece that is on its way (up to 1 MB of an
upload, 512 KB of a download), which on a slow network can take some seconds; the bar
says so meanwhile. After a cancel nothing half-done is left: a download is written to
the Mac only when it has arrived whole, and an upload leaves the file that was there
before as it was. Files that had already arrived whole stay. One transfer runs at a
time per window.

A file larger than 1 MB arrives under a helper name, `amifleet-xxxx.part`, in the same
drawer, and takes its own name only when all of it is there. If the upload breaks off,
the file that was there before is untouched and the helper file is removed; should the
Amiga be gone at that moment, it stays behind and can be deleted. Replacing a file
therefore needs room for the old and the new one for a moment.

The older Amiga file systems (OFS, FFS) keep only 30 characters of a name and cut
the rest off without a word, the ending included. If a name is longer, amifleet
asks first and offers a shortened one that keeps the ending. It does not ask for
the RAM Disk or for a drawer that already holds a longer name, because there the
whole name stays.

The list works like one in the Finder. A click selects a row, ⌘-click adds or removes
one, ⇧-click takes the range; a double-click opens a drawer or edits a text file.
Once a row is selected the keyboard works too: ↑ and ↓ move (with ⇧ they extend),
Return or ⌘↓ opens, ⌘↑ goes to the drawer above, ⌘A selects all, Backspace deletes
after asking, Esc clears the selection. Click **Name**, **Size** or **Date** above the
list to sort by it, and again to turn the order round; drawers stay on top. With
several rows selected, right-click offers to save them all into a folder on the Mac
or to delete them, after one question that names them.

**Rename…** in the right-click menu gives a file or drawer another name in the same
drawer, and **New Drawer…** makes one. As with deleting, a name with a character
AmigaDOS reads as a pattern is refused, and a name longer than 30 characters is
queried where the file system would cut it off.

To delete a file, click the trash button in its row or right-click it and choose **Delete…**; a drawer can be deleted
the same way once it is empty. amifleet asks first, and there is no trashcan in
between. A name with characters AmigaDOS reads as a pattern (`#`, `?`, `*`, `'`
and the like) is refused, so that never more than the one file goes; delete such a
file in the Shell.

To follow a log, right-click the file and choose **Read along** (agent 0.14+). The
window shows the end of the file and adds new lines every two seconds; scroll up and
it stays where you are. ☆ keeps the log in the **Logs** menu of the files window.
AmigaOS has no system log of its own: logs come from programs such as Sashimi or
SnoopDos, or from a command redirected with `>>`. While a program keeps its file
locked, the log appears only once the program closes it. Files in `T:` and `RAM:`
are gone after a restart.

If a broken Startup-Sequence keeps the Amiga from booting: hold both mouse
buttons at power-on, choose **Boot With No Startup-Sequence**, then type
`Copy S:Startup-Sequence.amifleet S:Startup-Sequence`.

The light on a tile has a shape and a word of its own for each state, so that it
reads without colour: a green dot for an Amiga that answers, a red ring and *off* for
one that does not, an orange square and *in use* for one that another client holds,
two orange bars and *paused* for one paused at its keyboard. For the last two
the tile says by whom and for how long.
Shell, screen and files are refused until then (agent 0.17+).

amifleet can take part in this. **Reserve Amiga**, in the Amiga menu and on a tile's
right-click menu, reserves the machine for this Mac: other programs are then refused
until you choose **Give Up the Reservation** or quit amifleet. While amifleet is open
it keeps the reservation by itself. If somebody else holds the Amiga, amifleet queues
and the tile shows its place; it gets the machine when its turn comes. The name
amifleet gives is set in the Settings (`amifleet-` and four characters to begin with);
on the Amiga, `ENV:amiagent.prio` decides by that name which priority is allowed.
amifleet never takes the Amiga away from somebody who holds it.

Right-click a tile and choose **Restart Amiga…** to reboot it (agent 0.15+). It
comes back on the board only if amiagent starts at boot.

**Settings** (⌘,) are in four sections, all applied at once and remembered:

- **Appearance**
  - **Theme** — *Workbench 1.2*, *Workbench 3* (the default) or *macOS*, which
    follows your light/dark setting. Also in the menu bar under **View → Theme**.
    In the macOS theme the controls of each window sit in the window's own toolbar;
    on a Workbench they sit in a drag bar inside the window.
  - **Text size** — *Small* (the default), *Medium* or *Large*. Nothing is set
    smaller than 10 points.
  - **Language** — German or English; by default amifleet follows the system
    language. macOS's own menu items follow at the next launch.
- **Machines** — **Show CPU load**, on by default. Off, amifleet no longer asks for
  it, and the measuring program on the Amiga ends after about 15 seconds. The uptime
  stays.
- **Notifications** — **Notify when an Amiga stops answering or is back**, off by
  default. Switched on, macOS asks once whether amifleet may show notifications. From
  then on an Amiga that was on and has not answered for 30 seconds is reported, and
  reported again when it answers, with how long it was away. A shorter silence is not
  reported, and neither is an Amiga that was off when amifleet started. amifleet has
  to be open for this; its window may be hidden or behind others. An Amiga you restart
  yourself is reported like any other. An agent older than 0.21 does not answer while
  it runs a long command, so it is reported as silent for that time. If macOS refuses,
  the Settings say so: allow amifleet under **System Settings → Notifications**.
- **Reserving** — the name under which amifleet reserves an Amiga.

**Reading and copying.** A message that does not fit its line (on a tile, in a status
line) shows in full as a tooltip; a click on it opens it in a small sheet where it can
be selected and copied. The right-click menu of a tile has **Copy Values** and
**Copy Address**, that of a file or drawer **Copy Path**, that of a line in the boot
sequence **Copy Line**.

**VoiceOver.** Buttons that show only a symbol, the lock, the load curve, the bars
and the live picture carry a spoken name; the light on a tile says its state.

---

## 6. Shell, report, ARexx and tasks

**Shell** opens an AmigaDOS shell. Type a command
(`Dir SYS:`, `Version`, `Avail`, `List Work:`…), press Return, and you get the
return code and captured output, exactly as if you were at the machine. Output
on OS 3.2+ includes stderr. Colour codes are left out of what a program prints, and a progress line it wrote over several times is shown as it stood at the end.

A command that takes longer than five seconds carries on in the background, and
its output appears when it ends (without a return code). Meanwhile the bar above
the input line offers:

- **Stop** — sends Ctrl-C. Not every program obeys it.
- **Let go** (agent 0.15+) — leaves the command running and frees the shell. Its
  output is lost.

The Amiga runs one command at a time, so the next one has to wait for either.

With an agent from 0.21 the Shell offers **Wait for the end (return code)**. It is
off to begin with. Switched on, the Shell waits up to ten minutes for a command, so
you get its return code however long it takes, and Stop and Let go reach it at
once. The price: Files and the screen stand still until the command has ended.
The tile stays up to date.

**Report** shows every field the agent publishes and, under **Drives**, the disks and
partitions with their size and file system (agent 0.14+), each with a bar for how full
it is. The bars are read when the window opens and on **Refresh**, with the AmigaDOS
command `Info`; while a command runs in the shell they have to wait. A drive whose
figures can't be made out has no bar.

**Boot sequence** shows what the Amiga is told to run when it starts, as a tree:
`S:Startup-Sequence`, the scripts it calls, and what is loaded from `DEVS:DOSDrivers`,
`DEVS:Monitors` and `SYS:WBStartup`. It only reads. Double-click a line to edit the
script. AmigaOS keeps no record of a boot, so this is the plan, not what happened: of
an `If` you see every branch. *running* means a program of that name is active now;
many finish on purpose. *icon only* is an icon in `WBStartup` that names no program. *missing* means the Amiga can't find the file;
*not there, skipped* that the script allows for it with `If EXISTS`. Tokens and
passwords in the scripts are shown as ••••.

**Packages** lists what [amipkg](https://github.com/thomas-luebker/amipkg) has installed;
click a package for its files. It only looks. *Check for updates* asks amipkg on the
Amiga, which compares with the catalog of its last `amipkg update`. If amipkg was set
up without the assign `AMIPKG:`, enter its drawer once.

**ARexx** opens a window for scripts. It lists the programs that can be controlled;
click one to start a script for it. ⌘R runs the script, ⌘S keeps it for all your
machines. What the script hands to `return` is shown; output of `say` is not. ARexx
(RexxMast) must be running on the Amiga. While a script runs, an agent from 0.21
still answers status requests, so the tile stays up to date, and keeps everything
else until the script has ended. A window that only reads, such as Files or Screen,
then says that the Amiga is busy and gets its answer afterwards, for up to five
minutes; anything that changes the Amiga is not sent twice and reports an error
instead. An older agent answers nothing meanwhile. **A script that never ends blocks
the agent** until you type `HI` in a Shell on the Amiga. *Unfreeze IMP*, formerly a
button in the report, is one of the scripts supplied.

**Tasks** shows what is running and at which priority, and changes it (agent 0.12+).
Be careful with priorities above 0 and with system tasks: either can lock up the
Amiga.

---

### Backup

**Backup** (right-click the tile) copies drawers of the Amiga to the Mac. Name them in
**Drawers**, separated by commas: volumes, assigns or drawers such as `S:, DEVS:,
ENVARC:, Work:Projects`. Everything below them is included; links are not followed.
**Back up now** starts a run, **Cancel** stops it and keeps nothing of it.

Every run is a state of its own, a folder named by date and time inside
`Documents/amifleet Backups/<name of the Amiga>` (**Choose…** picks another place). In
it the files lie as they were, with the volume as the first folder, next to a
`manifest.json` that holds what the Mac cannot: the Amiga's date and protection bits
of every file. A file that has not changed since the run before is not fetched again
but linked, so every state is complete and still costs only what changed. You can
open, copy or delete a state in the Finder like any folder.

Pick a state on the left to see what changed against the one before: **Changed**,
**New**, **Gone**, and what could not be read, say a file a program had open.
**Restore…** puts a single file back on the Amiga after asking, with its protection
bits and its date; a deleted file is taken from the state before. **Restore All…**
compares the whole state with the Amiga first and tells you how many files are missing
there, how many differ and how many are the same; after you agree it puts back the
missing and the differing ones and makes drawers that are gone. Files that were
changed on the Amiga after the backup are named with a warning: you then choose
whether to keep them and restore the rest, or to replace them too. It never deletes
anything on the Amiga: a file that is there but not in the backup stays. File comments
are not backed up, because the agent does not report them.

**Schedule** backs an Amiga up by itself, daily or weekly, as soon as the time has
come, while amifleet is open and the Amiga is on; it does not wake either. A scheduled
run in which nothing changed keeps no new state.

**Keep** sets how many states of this Amiga stay: all of them, which is how it starts,
or the newest 5, 10, 20 or 50. After each backup that kept a new state, by hand or by
schedule, the states beyond that number go to the Trash of the Mac, the oldest first,
and the line below says how many went. Choosing a smaller number moves nothing yet: the
window tells you how many the next backup will move. The states that stay are whole,
because a linked file belongs to every state that has it. To remove a single state,
right-click it for **Move to Trash…**.

While a backup runs, a live view of the same Amiga gets its turn between the files.
Renaming the Amiga in amifleet starts a new folder; move the old one if you want the
states to stay together.

### After a crash

**Last crash** (right-click the tile; needs amiagent 0.19) shows what can still be told
once the Amiga is back:

- **The alert.** The Amiga keeps the number of its last alert, the "Guru", over the
  reset that follows it, until it is switched off. amifleet shows the number, the task
  it names, and what the number says in words. A machine that just stood still or lost
  power leaves no alert.
- **The minutes before.** Started with `STATE=<file>`, the agent writes down free
  memory, the largest free block, the number of tasks and its last request once a
  minute (`STATEEVERY=<seconds>` changes that). After a crash the last eight of these
  lines are shown, so you can see whether memory ran out or which request came last.

The state file is off unless you ask for it: it is a write to that disk every minute,
and a crash in the middle of one leaves the disk to be validated. Put it on a hard disk
partition you can spare that for; `RAM:` is no use, it does not survive.

When there is a crash or an alert you have not looked at, the tile says so in red;
click it. Opening the window marks it as seen. **Copy as text** puts the report on the
clipboard, in English, for a bug report.

## 7. Live screen

![A live 1080p RTG desktop over the network](live-screen.png)

**Screen** opens a live view of the machine's frontmost display; the menu in its title
bar picks another one, say to see the Workbench behind a crashed program. Screens
further back are view only, because the Amiga takes input on the front one. amifleet is
frugal about it: twice a second it asks the agent only whether the screen has
*changed* (a cheap checksum, no pixels), and pulls only the changed rows where it
can: a line being typed, a clock, a menu. The header shows how many rows came, or
that it was the whole frame, and how long it took. A small palette screen is instant;
a whole 1920×1080 truecolour RTG desktop is several megabytes and takes a few seconds
on a real 68060, which is normal.

While a file is uploaded to the same Amiga, or a backup of it runs, the agent is busy with it: it serves one
request at a time. The view then says so at the bottom. Picture and typing follow in
steps, between two pieces of the upload, and nothing you type is lost. The upload
sends smaller pieces for as long as a live view of that Amiga is open, so it takes a
little longer.

- **Click** anywhere to click there on the Amiga (left/right/middle mouse).
- **Drag** windows, icons and scrollbars as usual.
- **Amiga menus** open as on the Amiga: hold the right mouse button (or Ctrl and the
  left one), move to the item, let go. On a large RTG screen the picture lags
  behind; the menu list under **Inspect** is quicker.
- **Inspect** lists windows and their gadgets: click one to press it, or ✎ to fill in a
  text field. **Menus** there shows the active window's menus; items with a
  shortcut can be picked directly.
- **Type** to send keystrokes — text goes through the Amiga's own keymap, so
  your umlauts and symbols come out right.
- **Special keys** — Return, Tab, Esc, arrows, function keys, Delete — are
  forwarded too.
- **Pause** freezes the refresh (handy on a slow RTG link, or to stop pulling
  frames while you read).

**Games.** Programs that read the mouse *directly* — ScummVM and other SDL games —
ignore ordinary clicks. Turn on **Game mouse** for those: amifleet then pushes the
pointer into the corner and moves it from there, so a click takes about a second.

---

## 8. Security — please read

amiagent runs whatever commands it is sent, and with the standard agent the
connection is **not encrypted**. amifleet inherits that trust model:

- **Always set a token**, and keep it to yourself.
- **Keep it on a network you trust.** Never forward port 7846 through your
  router to the internet.
- The board's Agent row will warn **OPEN, no token** for any machine running
  unprotected — treat that as a to-do, not a feature.

**Encryption.** If an agent was built with TLS, amifleet uses it automatically.
The padlock on each tile shows which it is: closed for encrypted, open for
cleartext. The first encrypted contact remembers the agent's certificate; after
that amifleet refuses a different certificate and never goes back to cleartext
for that machine. If you reinstalled the agent or removed its TLS, right-click
the tile and choose **Forget certificate…**.

**Tokens** are kept in your macOS keychain. If macOS asks whether amifleet may
use an "amifleet agent token", allow it.

The first time amifleet reaches out on your network, macOS may ask for **Local
Network** permission — allow it, or the app can't see your Amigas.

---

## 9. Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| Tile red, "Host is down" / "connect timeout" | The Amiga is off, the agent isn't running, or the IP is wrong. Start `amiagent`, check the address. |
| Tile red right after adding, token looks right | A **wrong token** makes the agent drop the connection. Right-click → Edit… and fix it. |
| "TLS certificate changed" or "TLS failed, not going unencrypted" | The agent was reinstalled or lost its TLS — right-click → **Forget certificate…**. If you changed nothing on the Amiga, find out why first. |
| Orange bar "Tokens: Keychain: …" | macOS refused access to the saved tokens. Unlock the keychain or allow access, then restart amifleet. |
| **Scan** finds nothing | Your Mac's firewall may block it, or the Amigas are on a different subnet than the Mac — use **Add a machine…** with the exact IP. |
| Live screen is slow / multi-second frames | Expected for a large RTG desktop over a ~1 MB/s link when much of the screen changes. Use **Pause** when you don't need updates; a smaller screen mode captures far faster. |
| VNC window says the Amiga "has no FPU" | The AmiVNC that amipkg installs uses FPU instructions. On an Amiga without an FPU (a plain 68020 or 68EC030, or a core that has none) it stops with program failure 8000000B and can take the Amiga down, so amifleet asks before it installs or starts it there. Use **Screen** instead. **Start Anyway** is for an AmiVNC build that needs no FPU. |
| VNC window says "AmiVNC did not start" and "Cannot open cybergraphics.library" | The AmiVNC that amipkg installs needs a graphics card system (Picasso96 or CyberGraphX) on the Amiga, also for native screens. Use **Screen** instead, which needs no AmiVNC, or install Picasso96. |
| Live screen stands still, "Files are being transferred" at the bottom | A file is going to that Amiga, or a backup is running. Keys and picture come through between its pieces; wait for the upload, nothing is lost. |
| Live screen says "The Amiga takes no input" | The Amiga's own input stands still, for instance because a program holds a lock that the input waits for. The picture and everything else go on; keys and mouse arrive again when that program lets go, otherwise only after a restart of the Amiga. Needs agent 0.22 or later: an older one hangs with it and the tile goes offline. |
| Live screen says "capture failed" | The agent is older than 0.5.0, or the screen mode can't be captured (needs OS 3.0+; colour needs `cybergraphics.library`). |
| Clicks in a game do nothing | That program tracks the mouse directly and can't be driven remotely (see §7). |

---

## 10. Uninstall

Quit amifleet and drag it from **Applications** to the Trash. It stores only a
small list of your machines in macOS preferences and their tokens in your
keychain (removing a machine deletes its token); nothing is installed
system-wide, and nothing changes on the Amigas.

#!/usr/bin/env python3
"""An agent double that, like amiagent, serves ONE connection at a time: while
it waits for an EXEC it accepts nothing else.

    serial_agent.py PORT MODE DIR

MODE: new, old (no PUTRANGE, ABANDON, REBOOT or LEASES), lease (new, with
leases that are really kept: AS, CLAIM, RELEASE, and BUSY for the others; the
command "take NAME" hands the machine to NAME), or beside (new, and
like amiagent 0.21 it answers PING and BREAK while it waits for an EXEC and keeps other
requests until then). Uploads land in
DIR. "sleep N" and "stubborn N" (ignores BREAK) are the only slow commands.
Prints one line per request: its code and, for text payloads, the text.
"""
import os, shlex, socket, struct, sys, threading, time, zlib

port, mode, root = int(sys.argv[1]), sys.argv[2], sys.argv[3]
files = {}                  # T: captures; None while the command holds them open
job = None
CLIP = [b""]
seq = 0
damage = 1                  # how many pieces of "damaged" get a wrong checksum
prot = {"script": "-s--rwed"}
full = 1                    # how many writes to an existing "full" run out of disk
drops = 1                   # how many pieces of "flaky" lose their connection
trouble = ""                # set by "next NAME": piece uploads behave as if to NAME


UITREE = """S 0 640x256 depth=4 "Workbench"
W 0 0 0 640x256 - "Pr fung"
G 1 10 10 60x12 button - "OK"
G 2 10 30 200x12 string - "" "alt"
G 3 10 50 200x12 string - "Name" "x"
G 7 10 70 60x12 button - "OK 2"
G 7 80 70 60x12 button - "OK 3"
G 7 80 90 60x12 button - "OK 3"
W 1 0 0 300x100 active ""
G 1 10 10 60x12 button - "OK"
"""
DEVICES = """P\tDF0\ttrackdisk.device\t0\t0\t512\t2\t11\t0\t79\t444f5300\t5\t2\t7ffffffe\t0
P\tDH0\tscsi.device\t0\t0\t512\t16\t63\t2\t2081\t50465303\t0\t1\tfffffffe\t1fe00
P\tDH1\tscsi.device\t0\t0\t512\t255\t63\t2082\t65000\t444f5307\t-128\t1\tfffffffe\t1fe00
U\ttrackdisk.device\t0\t0\t0\t0
U\tscsi.device\t0\t0\t512\t1048576000
"""
INFO = """Angemeldete Datentr\xe4ger:
Unit        Size    Used    Free Full Errs   Status   Name
RAM:        1273K     2546       0 100%    0  Lesen/Schreiben RAM Disk
DF0:       Kein Datentr\xe4ger eingelegt
DH0:        1024M  1950000  147152  93%    0  Lesen/Schreiben Work
DH1:       482,0G 20971520 83886080  20%    0  Read Only  Meine Daten
NET:          2T      100     300  60%    0  Read/Write Falsch

Verf\xfcgbare Datentr\xe4ger:
Work [Angemeldet]
"""
AVAIL = """Type  Available    In-Use   Maximum   Largest
chip    1303552     791552    2095104   1200000
fast  256901120   11534336  268435456 200000000
total 258204672   12325888  270530560 200000000
"""
MENUS = """W "Editor"
M 0 on "Projekt"
I 0 0 - 63488 - "O" "Laden..."
I 0 1 - 63520 - "" ""
I 0 2 - 63552 disabled "S" "Sichern"
M 1 on "Extras"
I 1 0 - 1 submenu "" "Stil"
I 1 0 0 2 checked \""" "Zitat"
I 1 0 1 3 uncheck "" "Ohne"
"""


class Err(Exception):
    pass


class Drop(Exception):
    pass


def exact(s, n):
    out = b""
    while len(out) < n:
        d = s.recv(min(65536, n - len(out)))
        if not d:
            raise EOFError
        out += d
    return out


def run(j):
    broke = j["stop"].wait(j["secs"])
    files[j["err"]] = b""
    files[j["out"]] = b"*** Break\n" if broke else b"fertig: Gr\xf6\xdfe\n"
    j["done"] = True


def reap():
    global job
    files.pop(job["out"], None)
    files.pop(job["err"], None)
    job = None


lease = {"holder": "", "queue": []}     # mode "lease": who has the machine, who waits
who = ""                                # the name the connection being served gave


def lease_lines():
    out = f"paused=0\nholder={lease['holder']}\nholder_prio=50\nholder_left=600\nholder_idle=0\nholder_note=\n"
    out += f"queue={len(lease['queue'])}\n"
    for n, name in enumerate(lease["queue"]):
        out += f"q{n + 1}={name} prio=50 waited=0 note=\n"
    if who:
        out += f"you={who}\nyour_prio_cap=50\n"
    return out


def leased(code, body):
    """The lease commands of mode "lease"; None for any other command."""
    if code == 0x1B:
        if not who:
            raise Err("CLAIM needs a client name: send AS first")
        if lease["holder"] in ("", who):
            lease["holder"] = who
            if who in lease["queue"]:
                lease["queue"].remove(who)
            return ("state=granted\nhow=granted\nprio=50\nttl=600\n" + lease_lines()).encode()
        if who not in lease["queue"]:
            lease["queue"].append(who)
        return (f"state=queued\npos={lease['queue'].index(who) + 1}\nprio=50\n" + lease_lines()).encode()
    if code == 0x1C:
        if lease["holder"] == who:
            lease["holder"] = lease["queue"].pop(0) if lease["queue"] else ""
        elif who in lease["queue"]:
            lease["queue"].remove(who)
        return b"released\n"
    if code == 0x1D:
        return lease_lines().encode()
    if code == 0x02 and body[2:].startswith(b"take "):       # somebody else takes it: "take NAME"
        lease["holder"] = body[7:].decode("latin-1")
        return b"\0\0\0\0"
    if lease["holder"] and lease["holder"] != who and code not in (0x01, 0x06):
        raise Err(f"BUSY: {lease['holder']} has this Amiga (prio 50) for 600 more seconds")
    return None


held = []                   # requests that came in while an EXEC was waited for


def beside():
    """Like amiagent 0.21: a PING is answered beside the waiting EXEC, anything
    else is kept and served once that has ended."""
    srv.settimeout(0.02)
    try:
        s, _ = srv.accept()
    except socket.timeout:
        return
    finally:
        srv.settimeout(None)
    try:
        head = exact(s, 12)
        body = exact(s, struct.unpack(">I", head[8:])[0])
    except (EOFError, OSError):
        s.close()
        return
    if head[4] in (0x01, 0x09):             # PING and BREAK get through
        answer(s, head, body)
    else:
        held.append((s, head, body))


def execute(body):
    global job, seq
    (wait,), cmd = struct.unpack(">H", body[:2]), body[2:].decode("latin-1")
    if job and job["done"]:
        reap()
    if job:
        raise Err(f'a command is still running after 9s and this agent runs one at a time: "{job["cmd"]}". '
                  "Send BREAK to try to stop it, ABANDON to give up on it.")
    verb, _, arg = cmd.partition(" ")
    if verb in ("Info", "Avail"):
        return b"\0\0\0\0" + (INFO if verb == "Info" else AVAIL).encode("latin-1")
    if cmd.endswith('amipkg" check'):
        return b"\0\0\0\0amiagent                 0.17.0 -> 0.17.1\n"
    if verb == "Protect":
        path, flags = shlex.split(arg)
        prot[path.split(":")[-1]] = "".join(c if c in flags else "-" for c in "hsparwed")
        return b"\0\0\0\0"
    if verb == "next":                      # the next upload in pieces misbehaves
        global trouble
        trouble = arg
        return b"\0\0\0\0"
    if verb == "MakeDir":
        try:
            os.mkdir(os.path.join(root, shlex.split(arg)[0].split(":")[-1]))
        except OSError:
            return b"\0\0\0\x14" + b"object already exists"
        return b"\0\0\0\0"
    if verb in ("Delete", "Rename"):
        names = [n.split(":")[-1] for n in shlex.split(arg) if n != "QUIET"]
        try:
            if names[-1] in prot and "d" not in prot[names[-1]]:
                raise OSError("object is protected from deletion")
            if verb == "Delete":
                os.remove(os.path.join(root, names[0]))
            elif os.path.exists(os.path.join(root, names[1])):
                raise OSError("object already exists")
            else:
                os.rename(os.path.join(root, names[0]), os.path.join(root, names[1]))
        except OSError as e:
            return b"\0\0\0\x14" + str(e).encode("latin-1")
        return b"\0\0\0\0"
    if verb not in ("sleep", "stubborn"):
        return b"\0\0\0\0" + cmd.encode("latin-1")
    seq += 1
    base = f"amiagent-0800abcd-{seq}"
    stop = threading.Event()
    job = dict(cmd=cmd, secs=float(arg), stop=stop, done=False, out=base + ".out",
               err=base + ".err", stubborn=verb == "stubborn")
    files[job["out"]] = files[job["err"]] = None
    threading.Thread(target=run, args=(job,), daemon=True).start()
    until = time.time() + wait
    while time.time() < until and not job["done"]:
        if mode == "beside":
            beside()
        else:
            time.sleep(0.02)                # nobody else is served meanwhile
    if job["done"]:
        out = files[job["out"]]
        reap()
        return b"\0\0\0\0" + out
    raise Err(f"still running after {wait}s. The agent is NOT stuck")


def put(body, ranged):
    global damage, drops, full, trouble
    off = 0
    if ranged:
        (off,), body = struct.unpack(">I", body[:4]), body[4:]
    n = struct.unpack(">H", body[:2])[0]
    name, data = body[2:2 + n].decode("latin-1").split(":")[-1], body[2 + n:]
    path = os.path.join(root, name)
    if ranged and trouble:
        name = trouble
    if name == "flaky" and off and drops:
        drops -= 1
        raise Drop
    if name == "full" and os.path.exists(path) and full:
        full = 0
        open(path, "wb").write(data[:3])
        raise Err("write failed (disk full or connection lost)")
    prot.pop(name, None)
    with open(path, "r+b" if off else "wb") as fh:
        fh.seek(off)
        fh.write(data)
        size = fh.seek(0, 2)
    total = zlib.adler32(data)
    if name == "damaged" and data and damage:
        damage, total = 0, total ^ 1
    return struct.pack(">III", off + len(data), size, total) if ranged else b""


def handle(code, body):
    global job
    if mode == "lease":
        reply = leased(code, body)
        if reply is not None:
            return reply
    if code == 0x01:
        return b"amiagent 0.21.0"
    if code == 0x02:
        return execute(body)
    if code == 0x03:
        name = body.decode("latin-1")
        if not name.startswith("T:"):
            try:
                return open(os.path.join(root, name.split(":")[-1]), "rb").read()
            except FileNotFoundError:
                raise Err(f'cannot open "{name}" for reading (DOS error 205)')
            except NotADirectoryError:
                raise Err(f'cannot open "{name}" for reading (DOS error 212)')
        name = name.removeprefix("T:")
        if name not in files:
            raise Err(f'cannot open "T:{name}" for reading (DOS error 205)')
        if files[name] is None:
            raise Err(f'cannot open "T:{name}" for reading (DOS error 202)')
        return files[name]
    if code == 0x04:
        return put(body, False)
    if code == 0x05:
        if body != b"T:":
            return "".join(f"F\t{os.path.getsize(os.path.join(root, n))}\t{prot.get(n, '----rwed')}\t01-Jan-99 00:00:00\t{n}\n"
                           for n in os.listdir(root)).encode("latin-1")
        return "".join(f"F\t0\t----rwed\t01-Jan-99 00:00:00\t{n}\n" for n in files).encode()
    if code == 0x06:
        return b"agent=amiagent 0.17.1\ncpu=68060\nchipram_free=1303552\nfastram_free=256901120\nkickstart=47.13\nvolumes=Work,RAM Disk\n"
    if code in (0x07, 0x0C) and os.path.exists(os.path.join(root, "screen")):
        px = open(os.path.join(root, "screen"), "rb").read()        # 64 wide, 4 greys
        y, h = struct.unpack(">2xH2xH", body[:8]) if body else (0, 0)
        px = px[y * 64:(y + h) * 64 if h else None]
        if code == 0x07:
            return struct.pack(">BBHHH", 1, 0, 64, len(px) // 64, 4) + bytes(c * 80 for c in range(4) for _ in "rgb") + px
        fnv = 2166136261
        for b in px:
            fnv = (fnv ^ b) * 16777619 & 0xFFFFFFFF
        return struct.pack(">I", fnv)
    if code == 0x07:                        # one 4x1 HAM6 line, or EHB on screen 1
        ehb = len(body) >= 9 and body[8] == 1
        pal = [(0, 0, 0), (0x10, 0x20, 0x30)] + [(0, 0, 0)] * 62
        px = bytes([1, 33, 0, 32]) if ehb else bytes([0x01, 0x2F, 0x3A, 0x15])
        return struct.pack(">BBHHH", 1, 2 if ehb else 1, 4, 1, 64) + b"".join(map(bytes, pal)) + px
    if code == 0x08:
        return b""
    if code == 0x0A:
        return b"\x02" + b"".join(struct.pack(">BHHBIB", i, 4, 1, 6, 0, len(t)) + t
                                 for i, t in enumerate((b"Spiel", b"Workbench")))
    if code == 0x0C:
        return struct.pack(">I", body[8] if len(body) >= 9 else 0)
    if code == 0x0D:
        return UITREE.encode("latin-1")
    if code == 0x0E:
        return b"ok"
    if code == 0x0F:
        return MENUS.encode("latin-1")
    if code == 0x14:
        off, length = struct.unpack(">II", body[:8])
        name = body[8:].decode("latin-1")
        path = os.path.join(root, name.split(":")[-1])
        if not os.path.exists(path) or os.path.exists(path + ".lock"):
            raise Err(f'cannot open "{name}" for reading (DOS error {202 if os.path.exists(path) else 205})')
        data = open(path, "rb").read()
        if off > len(data):
            raise Err("seek past end of file")
        return data[off:off + length]
    if code == 0x12:
        src = body.decode("latin-1")
        if "'TASKPRI" in src:
            name = src.split('"')[1]
            return b"\0\0\0\0" + (b"!gone" if name == "weg" else (name + " pri 0 -> -1").encode("latin-1"))
        if "'TASKLIST'" in src:
            return b"\0\0\0\0" + b"input.device (20), RAM (10), amiagent (0), imp3, Player (0)"
        return b"\0\0\0\x0a" if "kaputt" in src else b"\0\0\0\0" + b"42"
    if code == 0x13:
        return b"REXX\nDOPUS.1\nAMIAGENT\nIDCMP\nrexx_ced\nDOPUS.1\n"
    if code == 0x15:
        return DEVICES.encode("latin-1")
    if code == 0x09:
        if not job:
            raise Err("no command is running")
        if not job["stubborn"]:
            job["stop"].set()
        return b"sent Ctrl-C"
    if mode != "old":
        if code == 0x20:
            return CLIP[0]
        if code == 0x21:
            if not body or 0 in body:
                raise Err("CLIPPUT needs text")
            if len(body) > 8192:
                raise Err("payload larger than the 8 KiB command limit")
            CLIP[0] = bytes(body)
            return b""
        if code == 0x1E:
            return b"uptime=93784\nload=37\n"
        if code == 0x1F:
            return (b"alert=8100000F\nalert_task=0021A3C8\nnow=1546000000\nboot=1545999000\n"
                    b"state=Work:amiagent.state\nevery=60\n"
                    b"prev=t=1545990000 boot=1545900000 chip=1800000 fast=60000000 largest=40000000 tasks=31 cmd=INFO\n"
                    b"prev=t=1545990060 boot=1545900000 chip=1700000 fast=900000 largest=300000 tasks=33 cmd=PUTRANGE\n")
        if code == 0x17:
            if not job:
                raise Err("no command is running")
            job = None
            return b"abandoned"
        if code == 0x18:
            return b"rebooting"
        if code == 0x19:
            return put(body, True)
        if code == 0x1D:
            return ("paused=0\nholder=raytracer-1\nholder_prio=80\nholder_left=240\n"
                    "holder_idle=0\nholder_note=Test\nqueue=2\nq1=a prio=5 waited=0 note=\n").encode()
    raise Err("unknown command")


srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(16)
threading.Thread(target=lambda: (sys.stdin.read(), os._exit(0)), daemon=True).start()
print("ready", flush=True)


def answer(s, head, body):
    try:
        print(head[4], body[2:].decode("latin-1") if head[4] == 2 else
              body.hex() if head[4] == 8 else body.decode("latin-1") if head[4] in (14, 18) else
              "%d %d" % struct.unpack(">II", body[:8]) if head[4] == 20 else "", flush=True)
        try:
            status, reply = 0, handle(head[4], body)
        except Err as e:
            status, reply = 1, str(e).encode("latin-1")
        s.sendall(b"AMI0" + bytes([status, 0, 0, 0]) + struct.pack(">I", len(reply)) + reply)
    except (EOFError, OSError, Drop):
        pass
    s.close()


while True:
    while held:
        answer(*held.pop(0))
    s, _ = srv.accept()
    who = ""
    try:
        head = exact(s, 12)
        body = exact(s, struct.unpack(">I", head[8:])[0])
        if head[4] == 0x1A and mode != "old":   # AS: the name, then the request itself
            who = body.decode("latin-1")
            s.sendall(b"AMI0" + bytes(8))
            head = exact(s, 12)
            body = exact(s, struct.unpack(">I", head[8:])[0])
    except (EOFError, OSError):
        s.close()
        continue
    answer(s, head, body)

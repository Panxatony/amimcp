"""Client for the amiagent wire protocol (see ../PROTOCOL.md).

Standard library only — this is meant to be pointed at with `python3` and run,
with no venv to create and no packages to install before you can reach the
Amiga.
"""

from __future__ import annotations

import hashlib
import hmac
import ipaddress
import json
import os
import socket
import ssl
import struct
import tempfile
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass

# Trust-on-first-use fingerprints of each agent's self-signed certificate.
TLS_PINS = os.path.expanduser("~/.amiga-fleet/tls-pins.json")

MAGIC = b"AMI0"
HDRLEN = 12
MAXFRAME = 16 * 1024 * 1024

CMD_PING = 0x01
CMD_EXEC = 0x02
CMD_GET = 0x03
CMD_PUT = 0x04
CMD_LIST = 0x05
CMD_INFO = 0x06
CMD_SHOT = 0x07
CMD_INPUT = 0x08
CMD_BREAK = 0x09
CMD_SCREENS = 0x0A
CMD_POINTER = 0x0B
CMD_HASH = 0x0C
CMD_UITREE = 0x0D
CMD_AREXX = 0x12
CMD_REXXPORTS = 0x13
CMD_GETRANGE = 0x14
CMD_DEVICES = 0x15
CMD_RAWREAD = 0x16
CMD_ABANDON = 0x17
CMD_REBOOT = 0x18
CMD_PUTRANGE = 0x19
CMD_UIACT = 0x0E
CMD_MENUS = 0x0F
CMD_AUTH = 0x10
CMD_AS = 0x1A
CMD_CLAIM = 0x1B
CMD_RELEASE = 0x1C
CMD_LEASES = 0x1D
CMD_LOAD = 0x1E
CMD_LAST = 0x1F
CMD_CLIPGET = 0x20
CMD_CLIPPUT = 0x21

# CMD_CLAIM flags (agent/proto.h)
CLAIM_PREEMPT = 0x01
CLAIM_BREAK = 0x02

# CMD_INPUT ops (see agent/proto.h)
IN_MOVE = 1
IN_BUTTON = 2
IN_KEY = 3
IN_TEXT = 4
IN_CLICK = 5
IN_RMOVE = 6
IN_HOME = 7
IN_SCRIPT = 8
INS_WAIT = 9

BUTTONS = {"left": 0, "right": 1, "middle": 2}

# Qualifier bits, straight from devices/inputevent.h.
QUALIFIERS = {
    "shift": 0x0001, "lshift": 0x0001, "rshift": 0x0002,
    "capslock": 0x0004, "ctrl": 0x0008, "control": 0x0008,
    "alt": 0x0010, "lalt": 0x0010, "ralt": 0x0020,
    "amiga": 0x0040, "lamiga": 0x0040, "ramiga": 0x0080,
    "lcommand": 0x0040, "rcommand": 0x0080,
    "numpad": 0x0100,
}

# Amiga raw key codes for keys that have no printable character, so callers can
# say "return" instead of 0x44. Printable text goes through input_text(), which
# uses the Amiga's own keymap.
RAWKEYS = {
    "backspace": 0x41, "tab": 0x42, "enter": 0x43, "return": 0x44,
    "esc": 0x45, "escape": 0x45, "delete": 0x46, "del": 0x46,
    "help": 0x5F, "space": 0x40,
    "up": 0x4C, "down": 0x4D, "right": 0x4E, "left": 0x4F,
    "f1": 0x50, "f2": 0x51, "f3": 0x52, "f4": 0x53, "f5": 0x54,
    "f6": 0x55, "f7": 0x56, "f8": 0x57, "f9": 0x58, "f10": 0x59,
}

# CMD_PUTRANGE offset meaning "at the end of the file" (agent/proto.h).
PUTRANGE_APPEND = 0xFFFFFFFF

# Piece size for uploads larger than this. Well under the 16 MiB frame limit
# on purpose: on the A2000 (X-Surf-100) single 4 MB requests sometimes stalled
# for minutes while 1 MB pieces went through, and a failed piece is cheap to
# send again because PUTRANGE writes at an explicit offset.
UPLOAD_CHUNK = 1024 * 1024

ST_OK = 0x00
ST_ERR = 0x01
ST_AUTH = 0x02

SHOT_CHUNKY = 1
SHOT_RGB24 = 2
SHOTF_HAM = 0x01
SHOTF_EHB = 0x02

# Download piece size for files read in GETRANGE pieces.
DOWNLOAD_CHUNK = 1024 * 1024


class AmigaError(Exception):
    """The agent answered, and the answer was a refusal."""


class AmigaUnreachable(Exception):
    """We could not get a well-formed answer out of the agent at all."""


class _NoAS(Exception):
    """Internal: the agent predates CMD_AS."""


@dataclass
class DirEntry:
    is_dir: bool
    size: int
    protection: str
    date: str
    name: str
    # A soft link (LIST type L, agents newer than 0.13.0): is_dir is False even
    # when it points at a directory, so a recursive walk does not follow it.
    is_link: bool = False


@dataclass
class Screenshot:
    width: int
    height: int
    palette: list[tuple[int, int, int]] | None
    pixels: bytes
    mode: str = ""      # "ham6", "ham8" or "ehb" when decoded from one of those


def decode_ham(width: int, height: int, palette: list[tuple[int, int, int]],
               pixels: bytes, depth: int) -> bytes:
    """HAM6/HAM8 indices to RGB24.

    The top two bits of each pixel say what the rest means: 00 a base palette
    colour, 01 modify blue, 10 modify red, 11 modify green, keeping the other
    two components from the pixel to the left. Every line starts from colour 0.
    HAM6 has 4 data bits (scaled to 8 by repeating the nibble); HAM8 has 6,
    which replace the top 6 bits of the component.
    """
    data_bits = depth - 2
    dmask = (1 << data_bits) - 1
    base = [palette[i] if i < len(palette) else (0, 0, 0) for i in range(1 << data_bits)]
    out = bytearray(width * height * 3)
    o = 0
    for y in range(height):
        r, g, b = base[0]
        row = pixels[y * width:(y + 1) * width]
        for p in row:
            ctl = (p >> data_bits) & 3
            v = p & dmask
            if ctl == 0:
                r, g, b = base[v]
            else:
                if depth == 6:
                    v = v * 17
                if ctl == 1:
                    b = v if depth == 6 else (v << 2) | (b & 3)
                elif ctl == 2:
                    r = v if depth == 6 else (v << 2) | (r & 3)
                else:
                    g = v if depth == 6 else (v << 2) | (g & 3)
            out[o] = r; out[o + 1] = g; out[o + 2] = b
            o += 3
    return bytes(out)


def ehb_palette(palette: list[tuple[int, int, int]]) -> list[tuple[int, int, int]]:
    """Extra Half-Brite: colours 32-63 are 0-31 at half brightness."""
    first = list(palette[:32]) + [(0, 0, 0)] * max(0, 32 - len(palette))
    return first + [(r >> 1, g >> 1, b >> 1) for r, g, b in first]


def parse_kv(text: str) -> dict[str, str]:
    """key=value lines, as INFO and the lease commands answer."""
    out: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v
    return out


def _button(name: str) -> int:
    try:
        return BUTTONS[str(name).lower()]
    except KeyError:
        raise AmigaError(f"unknown mouse button {name!r} — use left, right or middle") from None


def _rawkey(key: str | int) -> int:
    if isinstance(key, int):
        return key
    k = str(key).lower()
    if k in RAWKEYS:
        return RAWKEYS[k]
    raise AmigaError(
        f"unknown key {key!r}. Named keys: {', '.join(sorted(RAWKEYS))}. "
        "For printable characters use input_text(), or pass a raw code as an int."
    )


def check_tls_pin(key: str, fingerprint: str, path: str | None = None) -> None:
    """Remember an agent's certificate the first time, refuse a different one."""
    path = path or TLS_PINS
    try:
        with open(path) as fh:
            pins = json.load(fh)
    except (OSError, ValueError):
        pins = {}
    known = pins.get(key)
    if known == fingerprint:
        return
    if known:
        raise AmigaError(
            f"the TLS certificate of {key} has changed (pinned {known[:16]}..., got "
            f"{fingerprint[:16]}...). If the agent was reinstalled, remove its entry "
            f"from {path}; otherwise something may be intercepting the connection."
        )
    pins[key] = fingerprint
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
    with os.fdopen(fd, "w") as fh:
        json.dump(pins, fh, indent=1, sort_keys=True)
    os.replace(tmp, path)


def _frame(code: int, payload: bytes) -> bytes:
    return MAGIC + bytes([code, 0, 0, 0]) + struct.pack(">I", len(payload)) + payload


AUTO_HOST = "auto"
DISCOVERY_MIN_INTERVAL = 10.0  # seconds between two searches after a failure

# -- the sweep: for agents that do not answer discovery -------------------------
#
# Every address of a /24 is tried for something that answers a PING like an
# agent. It proves nothing about who answered, and the token is sent to it, so
# AMIGA_HOST=auto does this only when asked to (AMIGA_SWEEP=on).


def local_networks() -> list[str]:
    """The /24 prefixes ("192.168.1") of this machine's own IPv4 addresses.

    Loopback, link-local and carrier-grade NAT ranges (VPNs such as Tailscale
    live there) are left out: no Amiga is going to be found on them.
    """
    prefixes: list[str] = []
    try:
        infos = socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)
    except socket.gaierror:
        infos = []
    for info in infos:
        ip = info[4][0]
        octets = ip.split(".")
        if len(octets) != 4:
            continue
        first, second = int(octets[0]), int(octets[1])
        if first == 127 or (first == 169 and second == 254) or (first == 100 and 64 <= second <= 127):
            continue
        prefix = ".".join(octets[:3])
        if prefix not in prefixes:
            prefixes.append(prefix)
    return prefixes


def _scan_targets(networks: list[str]) -> list[str]:
    """Expand "192.168.1", "192.168.1.0/24" or a single "192.168.1.42".

    Anything else raises ValueError: a /16 quietly read as one host would look
    exactly like an Amiga that is switched off.
    """
    targets: list[str] = []
    for entry in networks:
        net = entry.strip()
        if not net:
            continue
        if net.count(".") == 2 and "/" not in net:
            net += ".0"
        if net.endswith(".0") and "/" not in net:
            net += "/24"
        try:
            parsed = ipaddress.IPv4Network(net, strict=False)
        except ValueError:
            parsed = None
        if parsed is None or parsed.prefixlen not in (24, 32):
            raise ValueError(f"AMIGA_SCAN: {entry.strip()!r} is not a /24 network or a single IPv4 address")
        if parsed.prefixlen == 32:
            targets.append(str(parsed.network_address))
        else:
            targets.extend(str(ip) for ip in parsed.hosts())
    return list(dict.fromkeys(targets))


def _looks_like_agent(ip: str, port: int, timeout: float) -> bool:
    try:
        sock = socket.create_connection((ip, port), timeout=timeout)
    except OSError:
        return False
    with sock:
        try:
            sock.settimeout(2.0)
            sock.sendall(_frame(CMD_PING, b""))
            hdr = b""
            while len(hdr) < HDRLEN:
                chunk = sock.recv(HDRLEN - len(hdr))
                if not chunk:
                    return False
                hdr += chunk
        except OSError:
            return False
    # ST_AUTH is a valid answer: the agent is there, it just wants the token first.
    return hdr[:4] == MAGIC and hdr[4] in (ST_OK, ST_AUTH)


def discover_agents(port: int = 7846, networks: list[str] | None = None,
                    timeout: float = 0.6, workers: int = 64) -> tuple[list[str], list[str]]:
    """Find every amiagent on the LAN. Returns (hosts, networks searched)."""
    nets = [n for n in (networks or local_networks()) if n.strip()]
    targets = _scan_targets(nets)
    if not targets:
        return [], nets
    with ThreadPoolExecutor(max_workers=min(workers, len(targets))) as pool:
        answers = pool.map(lambda t: _looks_like_agent(t, port, timeout), targets)
        return [ip for ip, found in zip(targets, answers) if found], nets


# -- discovery (agent 0.22, PROTOCOL.md "Discovery") ---------------------------
#
# One UDP packet asks everybody on the network who is there. An agent answers
# with its ports, version and name, signed with its token: whoever knows the
# token sees that this is its agent, and the token never travels.

DISCO_PORT = 7846
DISCO_ASK = 128                 # a question is as long as the longest answer
DISCO_FORMAT = 2                # 2: the answer names the agent's own address, signed
DISCO_LABEL = b"amiagent-discovery-2"


@dataclass
class Found:
    """What one agent answered."""
    host: str
    port: int
    tlsport: int                # 0: none
    version: str
    name: str
    has_token: bool
    signed: bytes
    mac: bytes

    def proves(self, token: str) -> bool:
        """True when the agent signed this answer with `token`. An agent
        without a token proves nothing."""
        if not self.has_token or not token:
            return False
        want = hmac.new(token.encode("latin-1"), self.signed, hashlib.sha256).digest()
        return hmac.compare_digest(want, self.mac)


def disco_question(nonce: bytes) -> bytes:
    return (b"AMIQ" + bytes([DISCO_FORMAT, 0, 0, 0]) + nonce[:16]).ljust(DISCO_ASK, b"\0")


def disco_answer(question: bytes, token: str, port: int, tlsport: int,
                 version: str, name: str, address: str = "127.0.0.1") -> bytes | None:
    """The answer an agent gives - what agent/disco.h does, for the fake agent
    and the tests. None for what an agent does not answer. `address` is the
    one the agent takes for its own."""
    if len(question) < DISCO_ASK or question[:4] != b"AMIQ" or question[4] != DISCO_FORMAT:
        return None
    v, n = version.encode("latin-1")[:15], name.encode("latin-1")[:48]
    head = (b"AMIA" + bytes([DISCO_FORMAT, (1 if token else 0) | (2 if tlsport else 0)])
            + struct.pack(">HHBB", port, tlsport, len(v), len(n)) + question[8:24]
            + socket.inet_aton(address))
    mac = hmac.new(token.encode("latin-1"), DISCO_LABEL + head + v + n, hashlib.sha256).digest()
    return head + mac + v + n


def disco_parse(data: bytes, nonce: bytes, host: str) -> Found | None:
    """Read an answer that came from `host`; None for anything that is not
    one to this question, or that names another address than the one it came
    from: somebody may have passed the question on to the agent and handed its
    answer back, to be taken for it and be sent the token."""
    if not 64 <= len(data) <= DISCO_ASK or data[:4] != b"AMIA" or data[4] != DISCO_FORMAT:
        return None
    flags = data[5]
    port, tlsport, vlen, nlen = struct.unpack(">HHBB", data[6:12])
    if len(data) != 64 + vlen + nlen or data[12:28] != nonce or port == 0:
        return None
    try:
        if socket.inet_aton(host) != data[28:32]:
            return None
    except OSError:
        return None
    text = data[64:]
    return Found(host=host, port=port, tlsport=tlsport if flags & 2 else 0,
                 version=text[:vlen].decode("latin-1"), name=text[vlen:].decode("latin-1"),
                 has_token=bool(flags & 1), signed=DISCO_LABEL + data[:32] + text, mac=data[32:64])


def broadcast_addresses() -> list[str]:
    """Where a question to everybody goes: the limited broadcast address, and
    the last address of the /24 this machine's default route leaves from. The
    standard library does not tell the netmask, so the second one is a guess
    that costs one packet when it is wrong. AMIGA_SCAN names others."""
    out = ["255.255.255.255"]
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))       # sends nothing; only picks a route
            mine = s.getsockname()[0]
        if not mine.startswith("127."):
            out.append(mine.rsplit(".", 1)[0] + ".255")
    except OSError:
        pass
    return out


def ask_agents(targets: list[str] | None = None, port: int = DISCO_PORT,
             wait: float = 1.0) -> list[Found]:
    """Ask, and collect the answers of `wait` seconds: one per agent. A
    target is a broadcast address or a single one, which also works across
    routers."""
    nonce = os.urandom(16)
    question = disco_question(nonce)
    found: dict[tuple[str, int], Found] = {}
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)

        def ask() -> None:
            for t in targets or broadcast_addresses():
                try:
                    s.sendto(question, (t.strip(), port))
                except OSError:
                    pass                      # no route to that one

        ask()
        end = time.monotonic() + wait
        again = time.monotonic() + min(0.35, wait / 2)   # UDP may lose one
        while True:
            now = time.monotonic()
            if again and now >= again:
                ask()
                again = 0.0
            if now >= end:
                break
            s.settimeout(max(0.01, min(end, again or end) - now))
            try:
                data, addr = s.recvfrom(512)
            except socket.timeout:
                continue
            except OSError:
                continue
            a = disco_parse(data, nonce, addr[0])
            if a is not None:
                found.setdefault((a.host, a.port), a)
    return sorted(found.values(), key=lambda a: (a.host, a.port))


def disco_choose(found: list[Found], token: str) -> tuple[Found | None, str]:
    """The agent to talk to, and a sentence about the outcome. With a token:
    the one that proves it. Without: the one that runs without a token. Never
    a pick among several - then the address has to be given."""
    if token:
        mine = [a for a in found if a.proves(token)]
        others = len(found) - len(mine)
        if not mine:
            return None, (f"{others} agent(s) answered, none of them holds AMIGA_TOKEN" if others
                          else "no agent answered")
    else:
        mine = [a for a in found if not a.has_token]
        if not mine:
            return None, (f"{len(found)} agent(s) answered, all of them want a token: set AMIGA_TOKEN"
                          if found else "no agent answered")
    if len(mine) > 1:
        where = ", ".join(f"{a.host}:{a.port}" + (f" ({a.name})" if a.name else "") for a in mine)
        what = "hold AMIGA_TOKEN" if token else "run without a token"
        return None, f"{len(mine)} agents {what}: {where}. Set AMIGA_HOST to the one you mean"
    a = mine[0]
    return a, f"amiagent {a.version} at {a.host}:{a.port}" + (f" ({a.name})" if a.name else "")


def ask_targets(networks: list[str]) -> list[str]:
    """Where the question goes for AMIGA_SCAN entries: a single address as it
    is, a /24 ("192.168.1", "192.168.1.0/24") as its broadcast address.
    Raises ValueError like _scan_targets for anything else."""
    _scan_targets(networks)
    out: list[str] = []
    for entry in networks:
        net = entry.strip()
        if not net:
            continue
        if net.count(".") == 2 and "/" not in net:
            net += ".0/24"
        elif net.endswith(".0") and "/" not in net:
            net += "/24"
        parsed = ipaddress.IPv4Network(net, strict=False)
        out.append(str(parsed.network_address if parsed.prefixlen == 32 else parsed.broadcast_address))
    return list(dict.fromkeys(out))


class Amiga:
    """One connection per request.

    The agent serves a single command per connection and then closes, which
    keeps its side a plain accept loop with no half-consumed socket state to
    recover from. Reconnecting costs one round trip on a LAN and buys us a
    daemon that cannot get wedged into an ambiguous state.
    """

    def __init__(self, host: str, port: int = 7846, token: str = "", timeout: float = 30.0,
                 client: str | None = None, scan: list[str] | None = None,
                 sweep: bool = False, disco_port: int = DISCO_PORT):
        # host="auto": find the agent on the LAN the first time it is needed,
        # and again if it stops answering — an Amiga on DHCP may come back
        # under a new address. The network is asked by UDP for the agent that
        # proves our token (ask_agents); its port comes with the answer.
        # `sweep` adds the search for agents that do not answer that question
        # (discover_agents): it tries every address, and the token then goes
        # to whatever answered like an agent. `scan` narrows both to the given
        # networks or addresses.
        self.auto = host.strip().lower() == AUTO_HOST
        self.host = "" if self.auto else host
        self.port = port
        self.token = token
        self.timeout = timeout
        # The name this client gives for machine leases (CMD_AS). Empty: say
        # nothing, as before 0.17.0 — fine until somebody holds a lease.
        if client is None:
            client = os.environ.get("AMIGA_CLIENT", "")
        self.client = client[:31]
        self._agent_has_as = True
        # Opt-in: every command is a new connection, and a handshake costs a
        # 68060 at 50 MHz about 2 s against 15 ms for plain.
        self.tls = os.environ.get("AMIGA_TLS", "off").lower() == "on"
        self.transport = "none"
        self._tls_retry_at = 0.0
        self.scan = scan
        self.sweep = sweep
        self.disco_port = disco_port
        self.tlsport = 0                # 0: port + 1
        self.asked = ""                 # what asking by UDP came to
        self.searched: list[str] = []
        self.candidates: list[str] = []
        self.scan_error = ""
        self._last_discovery = 0.0

    # -- discovery --------------------------------------------------------

    def discover(self, force: bool = False) -> bool:
        """Look for the agent on the LAN; True if it was found.

        First the network is asked for the agent that holds our token. Only
        with `sweep`, and only if that found nothing, every address is tried
        for something that answers like an agent. With several there is no
        telling which Amiga is meant, so none is taken.

        Rate-limited so that a long outage does not cost a search on every
        single call.
        """
        now = time.monotonic()
        if not force and self._last_discovery and now - self._last_discovery < DISCOVERY_MIN_INTERVAL:
            return False
        self._last_discovery = now
        self.candidates, self.searched, self.scan_error = [], [], ""
        try:
            targets = ask_targets(self.scan) if self.scan else None
        except ValueError as e:
            self.scan_error = str(e)
            return False
        found, self.asked = disco_choose(ask_agents(targets, self.disco_port), self.token)
        if found is not None:
            self.host, self.port, self.tlsport = found.host, found.port, found.tlsport
            return True
        if not self.sweep:
            return False
        self.candidates, self.searched = discover_agents(self.port, self.scan)
        if len(self.candidates) != 1:
            return False
        self.host, self.tlsport = self.candidates[0], 0
        return True

    def _unreachable_hint(self) -> str:
        if not self.auto:
            return "Is the Amiga on, is its TCP stack up, and is amiagent running?"
        if self.scan_error:
            return self.scan_error
        asked = f"AMIGA_HOST=auto: {self.asked or 'not searched yet'}."
        if not self.sweep:
            return (f"{asked} Is the Amiga on, its TCP stack up and amiagent running, "
                    "without NODISCOVER? Only an agent that answers discovery is found this "
                    "way: give an older one a fixed AMIGA_HOST, or set AMIGA_SWEEP=on to try "
                    "every address, which sends AMIGA_TOKEN to whatever answers like an agent. "
                    "AMIGA_SCAN=<address> asks one address, e.g. behind a router.")
        if len(self.candidates) > 1:
            return (f"{asked} The sweep found several amiagents on port {self.port} "
                    f"({', '.join(self.candidates)}) and will not guess. "
                    "Set AMIGA_HOST to the one you mean, or narrow AMIGA_SCAN to it.")
        nets = ", ".join(f"{n}.0/24" if n.count(".") == 2 else n for n in self.searched) or "no network"
        return (f"{asked} The sweep found no amiagent on port {self.port} in {nets}. "
                "Is the Amiga on, is its TCP stack up, and is amiagent running? "
                "AMIGA_SCAN=192.168.x.0/24 narrows or redirects the search.")

    # -- plumbing ---------------------------------------------------------

    def _connect_tls(self) -> socket.socket | None:
        """A pinned TLS connection on port+1, or None if the agent offers none."""
        tlsport = self.tlsport or self.port + 1
        try:
            raw = socket.create_connection((self.host, tlsport),
                                           timeout=min(self.timeout, 3.0))
        except OSError:
            return None
        try:
            # The handshake is real work for a 68k: seconds, not milliseconds.
            raw.settimeout(max(self.timeout, 30.0))
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE   # self-signed; pinned below instead
            sock = ctx.wrap_socket(raw)
            fingerprint = hashlib.sha256(sock.getpeercert(binary_form=True)).hexdigest()
        except OSError:                       # ssl.SSLError is an OSError
            raw.close()
            return None
        try:
            check_tls_pin(f"{self.host}:{tlsport}", fingerprint)
        except AmigaError:
            sock.close()
            raise
        return sock

    def _connect(self) -> socket.socket:
        if self.tls and time.monotonic() >= self._tls_retry_at:
            sock = self._connect_tls()
            if sock is not None:
                self.transport = "tls"
                return sock
            self._tls_retry_at = time.monotonic() + 60.0
        sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
        self.transport = "plain"
        return sock

    def _recv_exact(self, sock: socket.socket, n: int) -> bytes:
        chunks = []
        got = 0
        while got < n:
            b = sock.recv(min(65536, n - got))
            if not b:
                raise AmigaUnreachable(
                    f"connection closed after {got} of {n} expected bytes "
                    "(agent crashed, or a command is still running)"
                )
            chunks.append(b)
            got += len(b)
        return b"".join(chunks)

    def _read_response(self, sock: socket.socket) -> bytes:
        hdr = self._recv_exact(sock, HDRLEN)
        if hdr[:4] != MAGIC:
            raise AmigaUnreachable(
                f"bad frame magic {hdr[:4]!r} — is something other than amiagent "
                f"listening on {self.host}:{self.port}?"
            )
        status = hdr[4]
        (length,) = struct.unpack(">I", hdr[8:12])
        if length > MAXFRAME:
            raise AmigaUnreachable(f"agent announced an absurd frame length ({length})")
        body = self._recv_exact(sock, length) if length else b""

        if status == ST_OK:
            return body
        if status == ST_AUTH:
            raise AmigaError(
                "the agent requires a token — set AMIGA_TOKEN to the same value "
                "amiagent was started with"
            )
        raise AmigaError(body.decode("latin-1", "replace") or "unspecified agent error")

    def _open(self) -> socket.socket:
        """_connect(), finding the Amiga first (or again) when host is auto."""
        if self.auto and not self.host:
            if not self.discover():
                raise AmigaUnreachable(self._unreachable_hint())
        try:
            return self._connect()
        except OSError as e:
            if self.auto:
                # The address we found earlier may be stale: look again, once.
                stale = (self.host, self.port)
                if self.discover() and (self.host, self.port) != stale:
                    self._tls_retry_at = 0.0
                    try:
                        return self._connect()
                    except OSError as e2:
                        e = e2
            raise AmigaUnreachable(
                f"cannot reach amiagent at {self.host}:{self.port} ({e}). "
                + self._unreachable_hint()
            ) from e

    def _request(self, code: int, payload: bytes = b"", timeout: float | None = None) -> bytes:
        try:
            return self._request_once(code, payload, timeout)
        except _NoAS:
            # An agent older than 0.17.0 answered AS with "unknown command"
            # and hung up. Remember, and ask again without the name.
            self._agent_has_as = False
            return self._request_once(code, payload, timeout)

    def _request_once(self, code: int, payload: bytes = b"", timeout: float | None = None) -> bytes:
        sock = self._open()

        with sock:
            sock.settimeout(timeout if timeout is not None else self.timeout)
            try:
                if self.token:
                    sock.sendall(_frame(CMD_AUTH, self.token.encode("latin-1")))
                    self._read_response(sock)
                if self.client and self._agent_has_as:
                    sock.sendall(_frame(CMD_AS, self.client.encode("latin-1", "replace")))
                    try:
                        self._read_response(sock)
                    except AmigaError as e:
                        if "unknown command" in str(e):
                            raise _NoAS() from e
                        raise
                if len(payload) > MAXFRAME:
                    # The agent drops such a frame without answering, which
                    # reaches us as a bare BrokenPipeError halfway through
                    # sendall. Say what actually went wrong instead.
                    raise AmigaError(
                        f"request payload of {len(payload)} bytes exceeds the "
                        f"{MAXFRAME >> 20} MiB frame limit"
                    )
                try:
                    sock.sendall(_frame(code, payload))
                except (BrokenPipeError, ConnectionResetError) as e:
                    # The agent may have answered before closing — an error
                    # frame explaining the refusal can still be in our buffer.
                    try:
                        return self._read_response(sock)
                    except (OSError, AmigaUnreachable):
                        pass
                    raise AmigaUnreachable(
                        f"the agent closed the connection while we were still "
                        f"sending ({e.__class__.__name__}) — it refused the "
                        "request without an answer, or the link dropped"
                    ) from e
                return self._read_response(sock)
            except socket.timeout as e:
                raise AmigaUnreachable(
                    f"the Amiga did not answer within {timeout or self.timeout:.0f}s. "
                    "A long-running command blocks amiagent until it finishes."
                ) from e

    # -- commands ---------------------------------------------------------

    def ping(self) -> str:
        return self._request(CMD_PING).decode("latin-1", "replace")

    def exec_command(self, command: str, timeout: float = 120.0) -> tuple[int, str]:
        """Run a command. `timeout` is the agent's deadline, not just ours.

        The agent runs the command in a child process and gives up waiting
        after this many seconds, answering "still running" rather than hanging.
        Our own socket timeout is deliberately longer so that answer arrives
        instead of us timing out first and losing the explanation.
        """
        deadline = max(1, min(int(timeout), 65535))
        body = self._request(
            CMD_EXEC,
            struct.pack(">H", deadline) + command.encode("latin-1"),
            timeout=deadline + 15,
        )
        if len(body) < 4:
            raise AmigaUnreachable("truncated EXEC response")
        (rc,) = struct.unpack(">I", body[:4])
        # AmigaDOS return codes are small positives, but sign-extend anyway so
        # a -1 from a failed launch reads as -1 rather than 4294967295.
        if rc > 0x7FFFFFFF:
            rc -= 0x100000000
        return rc, body[4:].decode("latin-1", "replace")

    def break_command(self) -> str:
        """Ask the agent to Ctrl-C whatever command is stuck."""
        return self._request(CMD_BREAK).decode("latin-1", "replace")

    def abandon_command(self) -> str:
        """Leave a stuck command running and free the agent for the next one."""
        return self._request(CMD_ABANDON).decode("latin-1", "replace")

    def reboot(self) -> str:
        """Ask the Amiga to restart itself. Drops every session on the machine."""
        return self._request(CMD_REBOOT).decode("latin-1", "replace")

    def arexx(self, source: str, timeout: float = 60.0) -> tuple[int, str]:
        """Run an ARexx program string on the Amiga; return (rc, RESULT).

        The `source` is the program itself (not a script filename), so a
        one-liner like `address 'DOPUS.1'; command` drives any ARexx-aware app.
        Needs ARexx running (RexxMast); rc is the ARexx primary return code.
        """
        body = self._request(
            CMD_AREXX, source.encode("latin-1"), timeout=max(self.timeout, timeout)
        )
        if len(body) < 4:
            raise AmigaUnreachable("truncated AREXX response")
        (rc,) = struct.unpack(">I", body[:4])
        if rc > 0x7FFFFFFF:
            rc -= 0x100000000
        return rc, body[4:].decode("latin-1", "replace")

    def read_file(self, path: str) -> bytes:
        return self._request(CMD_GET, path.encode("latin-1"))

    def download(self, path: str, local_path: str, chunk: int = DOWNLOAD_CHUNK,
                 progress=None) -> int:
        """Copy a file of any size from the Amiga to `local_path`.

        GET answers in one frame, so it stops at 16 MiB; this reads GETRANGE
        pieces until a short one says the file has ended. Written to a temp
        file and renamed, so an interrupted copy never looks finished.
        Returns the byte count.
        """
        local_path = os.path.expanduser(local_path)
        d = os.path.dirname(os.path.abspath(local_path))
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".amiga-dl-")
        total = 0
        try:
            with os.fdopen(fd, "wb") as fh:
                while True:
                    piece = self.read_range(path, total, chunk)
                    fh.write(piece)
                    total += len(piece)
                    if progress:
                        progress(total)
                    if len(piece) < chunk:
                        break
            os.replace(tmp, local_path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return total

    # -- leases ---------------------------------------------------------------

    def claim(self, prio: int = 0, ttl: int = 600, preempt: bool = False,
              break_running: bool = False, note: str = "") -> dict[str, str]:
        """Take this Amiga, or a place in its queue (agent 0.17+, needs a client name)."""
        if not self.client:
            raise AmigaError("leases need a client name: set AMIGA_CLIENT")
        flags = (CLAIM_PREEMPT if preempt else 0) | (CLAIM_BREAK if break_running else 0)
        payload = struct.pack(">BBH", max(0, min(prio, 255)), flags,
                              max(0, min(int(ttl), 65535))) + note.encode("latin-1", "replace")[:47]
        return parse_kv(self._request(CMD_CLAIM, payload).decode("latin-1", "replace"))

    def release(self) -> dict[str, str]:
        if not self.client:
            raise AmigaError("leases need a client name: set AMIGA_CLIENT")
        return parse_kv(self._request(CMD_RELEASE).decode("latin-1", "replace"))

    def leases(self) -> dict[str, str]:
        return parse_kv(self._request(CMD_LEASES).decode("latin-1", "replace"))

    def load(self) -> dict[str, str]:
        """`uptime` in seconds and, from the second call on, CPU `load` in
        percent since the previous call. Needs agent 0.18."""
        return parse_kv(self._request(CMD_LOAD).decode("latin-1", "replace"))

    def last(self) -> dict:
        """What is known after a crash: `alert` and `alert_task` (exec's last
        alert, hex, absent if there was none), `now` and `boot` (the Amiga's
        clock, seconds), `state` (the file given with STATE=, or "off") and
        `prev`, the states the run before this one wrote down, oldest first,
        each a dict. Needs agent 0.19."""
        out: dict = {"prev": []}
        for line in self._request(CMD_LAST).decode("latin-1", "replace").splitlines():
            key, sep, value = line.partition("=")
            if not sep:
                continue
            if key == "prev":
                out["prev"].append(dict(f.split("=", 1) for f in value.split() if "=" in f))
            else:
                out[key] = value
        return out

    def clip_get(self) -> str:
        """The text on the Amiga's clipboard; empty if there is none or it
        holds something else. Needs agent 0.20."""
        return self._request(CMD_CLIPGET).decode("latin-1")

    def clip_put(self, text: str) -> None:
        """Put text on the Amiga's clipboard in place of what is there. A
        character the Amiga has no byte for raises UnicodeEncodeError; at most
        8 KiB. Needs agent 0.20."""
        self._request(CMD_CLIPPUT, text.encode("latin-1"))

    def rexx_ports(self) -> list[str]:
        """List the Amiga's public message ports — what ARexx can `address`."""
        text = self._request(CMD_REXXPORTS).decode("latin-1", "replace")
        return [p for p in text.split("\n") if p]

    def read_range(self, path: str, offset: int, length: int) -> bytes:
        """Read `length` bytes of a file starting at `offset`."""
        return self._request(
            CMD_GETRANGE, struct.pack(">II", offset, length) + path.encode("latin-1"),
            timeout=max(self.timeout, 120.0),
        )

    def devices(self) -> tuple[list[dict], list[dict]]:
        """The disks behind the mounted drives (agent 0.14+).

        Returns (partitions, units). A partition is one mounted drive with
        its exec device, unit and DosEnvec numbers; a unit is one distinct
        device+unit with the geometry it reports (0 when it cannot say).
        """
        text = self._request(CMD_DEVICES).decode("latin-1", "replace")
        parts, units = [], []
        for line in text.split("\n"):
            f = line.split("\t")
            if f[0] == "P" and len(f) == 15:
                parts.append(dict(name=f[1], device=f[2], unit=int(f[3]), flags=int(f[4]),
                                  block_bytes=int(f[5]), surfaces=int(f[6]),
                                  blocks_per_track=int(f[7]), low_cyl=int(f[8]),
                                  high_cyl=int(f[9]), dos_type=int(f[10], 16),
                                  boot_pri=int(f[11]), buf_mem_type=int(f[12], 16),
                                  mask=int(f[13], 16), max_transfer=int(f[14], 16)))
            elif f[0] == "U" and len(f) == 6:
                units.append(dict(device=f[1], unit=int(f[2]), flags=int(f[3]),
                                  sector_size=int(f[4]), total_sectors=int(f[5])))
        return parts, units

    def raw_read(self, device: str, unit: int, offset: int, length: int, flags: int = 0) -> bytes:
        """Read `length` raw bytes at `offset` from an exec device (agent 0.14+).

        Read-only. Offset and length are multiples of 512, length at most
        1 MiB; offsets past 4 GiB use NSCMD_TD_READ64 / TD_READ64.
        """
        payload = struct.pack(">IIIII", unit, flags, offset >> 32, offset & 0xFFFFFFFF, length)
        return self._request(CMD_RAWREAD, payload + device.encode("latin-1"),
                             timeout=max(self.timeout, 120.0))

    def write_range(self, path: str, offset: int, data: bytes) -> tuple[int, int]:
        """Write `data` into a file at `offset` (PUTRANGE, agent 0.16+).

        `offset` 0 creates or truncates the file, PUTRANGE_APPEND appends
        (creating the file if it is missing), any other offset must lie within
        the file. Returns (position after the write, file size). The agent's
        Adler-32 of what it received and the position it reached are checked
        here, so a piece that arrived short or landed elsewhere raises rather
        than leaving a quietly corrupt file.
        """
        if len(data) > UPLOAD_CHUNK * 8:
            raise AmigaError("write_range takes at most 8 MiB per call; use write_file or append_file")
        p = path.encode("latin-1")
        body = self._request(
            CMD_PUTRANGE, struct.pack(">IH", offset, len(p)) + p + data,
            timeout=max(self.timeout, 120.0),
        )
        if len(body) < 12:
            raise AmigaUnreachable("truncated PUTRANGE response")
        pos, size, adler = struct.unpack(">III", body[:12])
        want = zlib.adler32(data) & 0xFFFFFFFF
        if adler != want:
            raise AmigaError(
                f"PUTRANGE checksum mismatch on {path} at {offset}: the agent "
                f"received Adler-32 {adler:08x}, we sent {want:08x}"
            )
        if offset != PUTRANGE_APPEND and pos != offset + len(data):
            raise AmigaError(
                f"PUTRANGE on {path} ended at {pos}, expected {offset + len(data)}"
            )
        return pos, size

    def _has_putrange(self, path: str) -> bool:
        """Probe for PUTRANGE by creating `path` empty — which every chunked
        upload is about to do anyway. Older agents answer "unknown command"."""
        try:
            self.write_range(path, 0, b"")
            return True
        except AmigaError as e:
            if "unknown command" in str(e):
                return False
            raise

    def _upload_chunks(self, path: str, data: bytes, start: int, chunk: int,
                       progress=None) -> int:
        """Send `data` as PUTRANGE pieces at explicit offsets from `start`.

        Each piece names its own offset, so one that stalled or dropped is
        simply sent again (twice at most) without a gap or a duplicate.
        Returns the file size the agent reported after the last piece.
        """
        size = start
        for done in range(0, len(data), chunk):
            piece = data[done:done + chunk]
            for attempt in range(3):
                try:
                    _, size = self.write_range(path, start + done, piece)
                    break
                except AmigaUnreachable:
                    if attempt == 2:
                        raise
                    time.sleep(2.0)
            if progress:
                progress(done + len(piece), len(data))
        return size

    def write_file(self, path: str, data: bytes, chunk: int = UPLOAD_CHUNK,
                   progress=None) -> None:
        """Create or overwrite `path` with `data`, any size.

        Up to `chunk` bytes go as one PUT, as always. Larger data goes as
        PUTRANGE pieces of `chunk` bytes (agent 0.16+), each checked against
        the agent's Adler-32, and the final size is checked against the agent's
        own count. Against an older agent, data that still fits one frame falls
        back to a single PUT; anything larger raises rather than writing part
        of the file.
        """
        p = path.encode("latin-1")
        single = struct.pack(">H", len(p)) + p
        if len(data) <= chunk:
            self._request(CMD_PUT, single + data, timeout=max(self.timeout, 120.0))
            return
        if not self._has_putrange(path):
            if len(single) + len(data) <= MAXFRAME:
                self._request(CMD_PUT, single + data, timeout=max(self.timeout, 120.0))
                return
            raise AmigaError(
                f"{len(data)} bytes do not fit one {MAXFRAME >> 20} MiB frame and this "
                "amiagent has no PUTRANGE (needs 0.16.0+). Upgrade the agent, or upload "
                "parts and Join them on the Amiga. Nothing was written."
            )
        try:
            size = self._upload_chunks(path, data, 0, chunk, progress)
        except (AmigaError, AmigaUnreachable) as e:
            raise type(e)(f"upload of {path} stopped part-way, so the file on the "
                          f"Amiga is incomplete: {e}") from e
        if size != len(data):
            raise AmigaError(f"{path} is {size} bytes on the Amiga after upload, expected {len(data)}")

    def append_file(self, path: str, data: bytes, chunk: int = UPLOAD_CHUNK,
                    progress=None) -> int:
        """Append `data` to `path` (created if missing); returns the new size.

        The first piece is an append; the rest go at the offsets it reported,
        so a retried piece never lands twice. Needs agent 0.16+.
        """
        first = data[:chunk]
        try:
            pos, size = self.write_range(path, PUTRANGE_APPEND, first)
        except AmigaError as e:
            if "unknown command" in str(e):
                raise AmigaError("this amiagent has no PUTRANGE, so it cannot append (needs 0.16.0+)") from e
            raise
        if progress:
            progress(len(first), len(data))
        if len(data) > len(first):
            size = self._upload_chunks(path, data[len(first):], pos, chunk,
                                       (lambda d, t: progress(d + len(first), len(data)))
                                       if progress else None)
        return size

    def list_dir(self, path: str) -> list[DirEntry]:
        text = self._request(CMD_LIST, path.encode("latin-1")).decode("latin-1", "replace")
        entries = []
        for line in text.split("\n"):
            if not line:
                continue
            # Name is last and tab-separated because AmigaDOS names may contain
            # spaces but never tabs.
            parts = line.split("\t", 4)
            if len(parts) != 5:
                continue
            kind, size, prot, date, name = parts
            entries.append(
                DirEntry(
                    is_dir=(kind == "D"),
                    size=int(size) if size.isdigit() else 0,
                    protection=prot,
                    date=date,
                    name=name,
                    is_link=(kind == "L"),
                )
            )
        entries.sort(key=lambda e: (not e.is_dir, e.name.lower()))
        return entries

    def system_info(self) -> dict[str, str]:
        text = self._request(CMD_INFO).decode("latin-1", "replace")
        info = {}
        for line in text.split("\n"):
            if "=" in line:
                k, v = line.split("=", 1)
                info[k] = v
        return info

    def ui_tree(self) -> str:
        """SPIKE: the frontmost screen's Intuition window/gadget tree as text.

        The semantic complement to a screenshot — windows and gadgets with
        roles, labels and absolute click-ready bounds. Standard Intuition/
        GadTools GUIs only; custom-rendered screens are invisible here.
        """
        return self._request(CMD_UITREE).decode("latin-1", "replace")

    def _uiact(self, verb: str, gadget: str, window: str = "", text: str = "") -> str:
        parts = [verb, window, str(gadget)]
        if verb == "settext":
            parts.append(text)
        payload = "\t".join(parts).encode("latin-1", "replace")
        return self._request(CMD_UIACT, payload).decode("latin-1", "replace")

    def ui_click(self, gadget: str, window: str = "", double: bool = False) -> str:
        """SPIKE: click a gadget by identity, not coordinates.

        `gadget` is a GadgetID (numeric) or a case-insensitive label substring;
        `window` optionally scopes it by title substring or index. The agent
        resolves the gadget to its centre and clicks it. Raises AmigaError if
        nothing matches. Standard Intuition/GadTools GUIs only.
        """
        return self._uiact("dclick" if double else "click", gadget, window)

    def ui_set(self, gadget: str, text: str, window: str = "") -> str:
        """SPIKE: focus a string gadget by identity, clear it, and type `text`."""
        return self._uiact("settext", gadget, window, text)

    def menus(self, window: str = "") -> str:
        """SPIKE: a window's menu strip as text (default: the active window).

        Lines: 'W "title"', 'M m enabled "name"', and per item
        'I m i s code flags "key" "text"' where `key` is the keyboard shortcut
        and `code` the packed FULLMENUNUM. Standard Intuition menus only.
        """
        payload = window.encode("latin-1", "replace")
        return self._request(CMD_MENUS, payload).decode("latin-1", "replace")

    def menu_key(self, shortcut: str) -> str:
        """SPIKE: invoke a menu item by its keyboard shortcut char (right-Amiga+char)."""
        return self._uiact("menushort", shortcut[:1])

    def menu_select(self, item: str, window: str = "") -> str:
        """SPIKE: invoke a menu item by label. Reads the menu strip, finds the
        item whose text contains `item`, and triggers its keyboard shortcut.

        Raises AmigaError if there is no match, or the match has no shortcut
        (menu items without a Command key can't be invoked this way yet).
        """
        needle = item.lower()
        for line in self.menus(window).splitlines():
            if not line.startswith("I "):
                continue
            # I m i s code flags "key" "text"
            try:
                key = line.split('"')[1]
                text = line.split('"')[3]
            except IndexError:
                continue
            if needle in text.lower():
                if not key:
                    raise AmigaError(f"menu item {text!r} has no keyboard shortcut")
                return self.menu_key(key)
        raise AmigaError(f"no menu item matching {item!r}")

    # -- input injection --------------------------------------------------

    def input_move(self, x: int, y: int) -> None:
        self._request(CMD_INPUT, struct.pack(">BHH", IN_MOVE, x, y))

    def input_button(self, button: str = "left", down: bool = True) -> None:
        self._request(CMD_INPUT, struct.pack(">BBB", IN_BUTTON, _button(button), 1 if down else 0))

    def input_key(self, key: str | int, down: bool | None = None,
                  qualifiers: int = 0) -> None:
        """Send a keystroke — by default a complete press *and* release.

        Pass `down=True` or `down=False` only when half an event is genuinely
        wanted, such as holding a modifier across several other keys.

        The default used to be press-only, which is a quiet trap: nothing fails
        and nothing reports an error, the Amiga simply behaves as though a
        finger is resting on the key. A single unreleased Escape put ScummVM
        into permanent skip-cutscene state, where it ignores every mouse click —
        which reads as "mouse injection is broken", not "a key is stuck".
        """
        code = _rawkey(key)
        if down is None:
            self._request(CMD_INPUT, struct.pack(">BBBH", IN_KEY, code, 1, qualifiers))
            self._request(CMD_INPUT, struct.pack(">BBBH", IN_KEY, code, 0, qualifiers))
        else:
            self._request(
                CMD_INPUT,
                struct.pack(">BBBH", IN_KEY, code, 1 if down else 0, qualifiers),
            )

    def input_text(self, text: str) -> None:
        # A tick per character on the Amiga side, so allow generous time.
        self._request(CMD_INPUT, bytes([IN_TEXT]) + text.encode("latin-1", "replace"),
                      timeout=max(self.timeout, 5 + len(text) * 0.2))

    def input_click(self, x: int, y: int, button: str = "left", count: int = 1) -> None:
        self._request(CMD_INPUT,
                      struct.pack(">BHHBB", IN_CLICK, x, y, _button(button), count))

    # Intuition programs follow the pointer warp that input_move() sends. SDL
    # and other programs that read raw mouse deltas do not: they keep their own
    # cursor and never see the warp, so a warp-then-click lands wherever that
    # program last believed the pointer was. For those, move relatively.

    def input_move_rel(self, dx: int, dy: int) -> None:
        """Move the pointer by a delta. Works for SDL/game programs."""
        self._request(CMD_INPUT, struct.pack(">Bhh", IN_RMOVE, dx, dy),
                      timeout=max(self.timeout, 5 + (abs(dx) + abs(dy)) * 0.05))

    def input_home(self) -> None:
        """Pin the pointer in the top-left corner, establishing a known origin."""
        self._request(CMD_INPUT, bytes([IN_HOME]),
                      timeout=max(self.timeout, 15))

    def input_point(self, x: int, y: int) -> None:
        """Put an SDL program's cursor at (x, y) — home, then move by that much.

        Absolute positioning built out of relative moves. Slower than
        input_move() and only needed for programs that ignore pointer warps;
        prefer input_move() for Intuition applications.
        """
        self.input_home()
        self.input_move_rel(x, y)

    def input_script(self, events: list[tuple]) -> None:
        """Run a sequence of input events in ONE request.

        Each event is a tuple: ("move", x, y), ("rmove", dx, dy),
        ("button", name, down), ("key", key, down, quals), ("home",),
        ("wait", ticks) — one tick is 1/50 s.

        Every other input call opens its own connection, so a press and a
        release land hundreds of milliseconds apart and programs read that as a
        held button rather than a click. Here the gaps are the Amiga's own
        ticks, which is what drags and double-clicks actually need.
        """
        out = bytearray([IN_SCRIPT, len(events)])
        for ev in events:
            kind = ev[0]
            if kind == "move":
                out += struct.pack(">BHH", IN_MOVE, ev[1], ev[2])
            elif kind == "rmove":
                out += struct.pack(">Bhh", IN_RMOVE, ev[1], ev[2])
            elif kind == "button":
                out += struct.pack(">BBB", IN_BUTTON, _button(ev[1]), 1 if ev[2] else 0)
            elif kind == "key":
                out += struct.pack(">BBBH", IN_KEY, _rawkey(ev[1]),
                                   1 if ev[2] else 0, ev[3] if len(ev) > 3 else 0)
            elif kind == "home":
                out += bytes([IN_HOME])
            elif kind == "wait":
                out += struct.pack(">BH", INS_WAIT, ev[1])
            else:
                raise AmigaError(f"unknown script event {kind!r}")
        ticks = sum(e[1] for e in events if e[0] == "wait")
        self._request(CMD_INPUT, bytes(out),
                      timeout=max(self.timeout, 10 + ticks / 50.0 + len(events)))

    def click_at(self, x: int, y: int, button: str = "left",
                 relative: bool = False) -> None:
        """Position and click as one atomic sequence.

        `relative=True` homes the pointer and moves by a delta instead of
        warping, for programs that ignore pointer warps (SDL).
        """
        move = [("home",), ("rmove", x, y)] if relative else [("move", x, y)]
        self.input_script(move + [("wait", 4), ("button", button, True),
                                  ("wait", 2), ("button", button, False)])

    # -- looking at the machine --------------------------------------------

    def screens(self) -> list[dict]:
        """Every open screen, front to back. Index 0 is frontmost.

        Worth having for two reasons: the client can derive its coordinate
        mapping from real dimensions instead of guessing, and a crashed program
        that leaves a blank screen in front no longer hides a healthy Workbench
        behind it — capture it by index.
        """
        body = self._request(CMD_SCREENS)
        if not body:
            raise AmigaUnreachable("empty screen list")
        out, at = [], 1
        for _ in range(body[0]):
            index, w, h, depth, modeid, tlen = struct.unpack(">BHHBIB", body[at:at + 11])
            at += 11
            title = body[at:at + tlen].decode("latin-1"); at += tlen
            out.append({"index": index, "width": w, "height": h,
                        "depth": depth, "modeid": modeid, "title": title})
        return out

    def pointer(self) -> dict:
        """Where Intuition's pointer is, and the screen it is on.

        Cheap enough to ask before every click. Note a program tracking raw
        mouse deltas keeps its own cursor that this cannot see.
        """
        body = self._request(CMD_POINTER)
        x, y, w, h = struct.unpack(">HHHH", body[:8])
        return {"x": x, "y": y, "screen_width": w, "screen_height": h}

    def region_hash(self, x: int = 0, y: int = 0, w: int = 0, h: int = 0,
                    screen: int = 0) -> int:
        """Checksum of a screen region — "has this changed?" without the pixels.

        Polling for a cutscene to finish or a status line to update otherwise
        means dragging whole frames across the wire to compare a few hundred
        bytes.
        """
        return struct.unpack(">I", self._request(
            CMD_HASH, struct.pack(">HHHHB", x, y, w, h, screen)))[0]

    def screenshot(self, timeout: float = 60.0, x: int = 0, y: int = 0,
                   w: int = 0, h: int = 0, screen: int = 0) -> Screenshot:
        """Capture a screen, or just a rectangle of one.

        A region is not a micro-optimisation. Reading a 320x14 status line out
        of a 1920x1080 truecolour frame moves ~6 MB over a ~1 MB/s link to
        answer a 4 KB question, and that ratio is the difference between
        watching a program and keeping up with it.
        """
        payload = b"" if not (x or y or w or h or screen) else \
            struct.pack(">HHHHB", x, y, w, h, screen)
        body = self._request(CMD_SHOT, payload, timeout=timeout)
        if len(body) < 8:
            raise AmigaUnreachable("truncated screenshot response")
        fmt, flags, width, height, ncolors = struct.unpack(">BBHHH", body[:8])
        off = 8

        if fmt == SHOT_CHUNKY:
            palbytes = ncolors * 3
            raw = body[off : off + palbytes]
            off += palbytes
            palette = [tuple(raw[i * 3 : i * 3 + 3]) for i in range(ncolors)]
            expected = width * height
        elif fmt == SHOT_RGB24:
            palette = None
            expected = width * height * 3
        else:
            raise AmigaUnreachable(f"unknown screenshot format {fmt}")

        pixels = body[off : off + expected]
        if len(pixels) != expected:
            raise AmigaUnreachable(
                f"screenshot truncated: got {len(pixels)} of {expected} pixel bytes"
            )
        if fmt == SHOT_CHUNKY and ncolors:
            # An index past the palette is wrong by definition. Agents before
            # 0.13.2 left the unused planes of their temp bitmap uncleared, so a
            # planar screen shallower than 8 came back with noise in the high
            # bits of every pixel; masking here fixes those without touching
            # the Amiga.
            mask = ncolors - 1
            if ncolors & mask == 0:
                pixels = pixels.translate(bytes(i & mask for i in range(256)))

        if fmt == SHOT_CHUNKY and flags & SHOTF_HAM:
            depth = 8 if ncolors > 64 else 6
            if x > 0:
                # A HAM pixel is only known from the ones to its left, back to
                # the line start, so grab from column 0 and crop.
                full = self.screenshot(timeout=timeout, x=0, y=y,
                                       w=(x + width), h=height, screen=screen)
                stride = full.width * 3
                rows = b"".join(full.pixels[r * stride + x * 3: r * stride + (x + width) * 3]
                                for r in range(full.height))
                return Screenshot(width=width, height=full.height, palette=None,
                                  pixels=rows, mode=full.mode)
            rgb = decode_ham(width, height, palette, pixels, depth)
            return Screenshot(width=width, height=height, palette=None, pixels=rgb,
                              mode=f"ham{depth}")
        if fmt == SHOT_CHUNKY and flags & SHOTF_EHB:
            return Screenshot(width=width, height=height, palette=ehb_palette(palette),
                              pixels=pixels, mode="ehb")
        return Screenshot(width=width, height=height, palette=palette, pixels=pixels)

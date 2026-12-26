#!/usr/bin/env python3
"""Linux receiver: replays the Mac's pointer and keyboard through /dev/uinput and
keeps the clipboard in sync both ways. Works on Wayland (labwc) and X11.
Stdlib only; clipboard sync additionally needs wl-clipboard.

READ FIRST: AGENTS.md in this repo is the agent brief (architecture, protocol,
traps). The SETUP CONTRACT below is the authority for udev, systemd and the
desktop-menu integration.

Run:   python3 receiver.py                     # device pairing (recommended)
       python3 receiver.py --token secret      # legacy shared token
Test:  python3 receiver.py --dry-run           # prints events, touches nothing

===========================================================================
SETUP CONTRACT
===========================================================================
This file is the source of truth for how the service and the desktop menu are
supposed to be wired up. Follow it exactly; do not invent flags.

1. Permissions (once)
----------------------
/dev/uinput must be writable by the user running the receiver. udev rule:

    echo 'KERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"' \
      | sudo tee /etc/udev/rules.d/60-glide-uinput.rules
    echo uinput | sudo tee /etc/modules-load.d/uinput.conf
    sudo udevadm control --reload-rules && sudo udevadm trigger
    sudo usermod -aG input "$USER"        # then log out and back in

Never run it as root: the created virtual devices would belong to root, and
the clipboard tools need the user's Wayland session.

2. systemd -- user service, not system
--------------------------------------
Clipboard sync needs WAYLAND_DISPLAY/XDG_RUNTIME_DIR from the graphical
session, which a system service does not have. Use a *user* unit so it starts
with the session:

    # ~/.config/systemd/user/glide.service
    [Unit]
    Description=Glide receiver (Mac pointer/keyboard bridge)
    After=graphical-session.target
    PartOf=graphical-session.target

    [Service]
    Type=simple
    ExecStart=/usr/bin/python3 %h/glide/receiver.py --port 24800
    ExecReload=/bin/kill -HUP $MAINPID
    Restart=on-failure
    RestartSec=2

    [Install]
    WantedBy=graphical-session.target

    systemctl --user daemon-reload
    systemctl --user enable --now glide

Logs:  journalctl --user -u glide -f

If clipboard sync is not wanted, a system unit works too, but then pass
--no-clipboard, and it must still run as a normal user with the input group.

3. Pairing state the menu may read
----------------------------------
* ~/.config/glide/pairing-code   JSON {"code": "482913", "expires": <epoch>}
  Written when a code is generated, deleted when it is used. Show the code
  only while time.time() < expires; otherwise show "no active code".
* ~/.config/glide/paired.json    {"devices": {"<name>": "<hex key>"}}
  The paired machines. Never log or display the key values.

Menu actions map to these commands (all as the desktop user):

  status           systemctl --user is-active glide
  pairing code     read ~/.config/glide/pairing-code (see expiry)
  new code         systemctl --user reload glide      # sends SIGHUP
  forget one       systemctl --user stop glide
                   python3 receiver.py --forget "<name>"
                   systemctl --user start glide
  forget all       systemctl --user stop glide
                   python3 receiver.py --reset-pairing
                   systemctl --user start glide
  live log         journalctl --user -u glide -f

Closing the TCP connection (Mac "Disconnect") is enough to release control:
the receiver releases every held key on disconnect.

===========================================================================
WIRE PROTOCOL (one text line per message on the TCP stream)
===========================================================================
  receiver -> sender   CHALLENGE <nonce>              legacy token mode
                       CHALLENGE <nonce> pair|key     device pairing mode
  sender   -> receiver AUTH <hex hmac-sha256(secret, nonce)>
  receiver -> sender   PAIRED                         (pairing: key follows)
  sender   -> receiver KEY <hex device key> <name>
  receiver -> sender   OK abs|rel [udp=<port> <token hex>]
  sender   -> receiver M <dx> <dy>      relative motion (legacy)
                       P <seq> <x> <y>  absolute position, 0..32767 per axis
                       K <evdev> <0|1>  key / mouse button
                       S <h> <v>        scroll
                       R               release every held key
  both ways            C <base64 utf8>  clipboard text

Motion may also arrive as UDP datagrams, "<8s token><u32 seq><i32 x><i32 y>"
big-endian, carrying the same absolute position and sequence as P.
"""
import argparse
import base64
import signal
import fcntl
import hashlib
import hmac
import json
import os
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time

EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
REL_X, REL_Y, REL_HWHEEL, REL_WHEEL = 0, 1, 6, 8
ABS_X, ABS_Y = 0, 1
ABS_MAX = 32767
BTN_CODES = (0x110, 0x111, 0x112)  # left, right, middle
MAX_CLIP = 500_000  # bytes

UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_RELBIT = 0x40045566
UI_SET_ABSBIT = 0x40045567
UI_DEV_SETUP = 0x405C5503
UI_ABS_SETUP = 0x401C5504
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502


class UInputDevice:
    def __init__(self, name, keys=(), rels=(), abss=()):
        self.lock = threading.Lock()  # key/TCP thread and UDP motion thread share the fd
        try:
            self.fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        except PermissionError:
            sys.exit(
                "No permission for /dev/uinput. Quick test: run with sudo.\n"
                "Proper fix: udev rule  KERNEL==\"uinput\", GROUP=\"input\", "
                "MODE=\"0660\"  plus your user in the 'input' group."
            )
        except FileNotFoundError:
            sys.exit("/dev/uinput missing. Try: sudo modprobe uinput")
        if keys:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_KEY)
            for c in keys:
                fcntl.ioctl(self.fd, UI_SET_KEYBIT, c)
        if rels:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_REL)
            for c in rels:
                fcntl.ioctl(self.fd, UI_SET_RELBIT, c)
        if abss:
            fcntl.ioctl(self.fd, UI_SET_EVBIT, EV_ABS)
            for c in abss:
                fcntl.ioctl(self.fd, UI_SET_ABSBIT, c)
                # struct uinput_abs_setup: u16 code, 2 pad, absinfo{6 x s32}
                info = struct.pack("=H2x6i", c, 0, 0, ABS_MAX, 0, 0, 0)
                fcntl.ioctl(self.fd, UI_ABS_SETUP, info)
        setup = struct.pack("=HHHH80sI", 0x03, 0x1234, 0x5678, 1, name.encode(), 0)
        fcntl.ioctl(self.fd, UI_DEV_SETUP, setup)
        fcntl.ioctl(self.fd, UI_DEV_CREATE)

    @staticmethod
    def pack(etype, code, value):
        return struct.pack("llHHi", 0, 0, etype, code, value)

    def write(self, data):
        # /dev/uinput is opened non-blocking. If the kernel queue is momentarily
        # full os.write raises EAGAIN and the event is silently lost, which the
        # user sees as a cursor stutter. Retry a little instead of dropping it.
        with self.lock:
            for _ in range(50):
                try:
                    os.write(self.fd, data)
                    return
                except BlockingIOError:
                    time.sleep(0.0002)
            os.write(self.fd, data)  # last attempt: let a real error surface

    def emit(self, etype, code, value):
        self.write(self.pack(etype, code, value))

    def sync(self):
        self.emit(EV_SYN, 0, 0)

    def close(self):
        try:
            fcntl.ioctl(self.fd, UI_DEV_DESTROY)
        finally:
            os.close(self.fd)


class Output:
    """The virtual keyboard/mouse, or a printer when dry=True."""

    def __init__(self, dry=False, use_abs=True):
        self.dry = dry
        self.pressed = set()
        self.main = self.absdev = None
        if dry:
            return
        keys = list(range(1, 249)) + list(BTN_CODES)
        self.main = UInputDevice("kvm-poc", keys=keys,
                                 rels=(REL_X, REL_Y, REL_HWHEEL, REL_WHEEL))
        if use_abs:
            try:
                self.absdev = UInputDevice("kvm-poc-abs", keys=BTN_CODES,
                                           abss=(ABS_X, ABS_Y))
            except OSError as e:
                print("absolute pointer device unavailable:", e,
                      "- cursor will not jump to the entry point")
        time.sleep(0.5)  # let the compositor notice the new devices

    def _emit(self, dev, t, c, v):
        if self.dry:
            print(f"emit {'abs' if dev == 'abs' else 'main'} type={t} code={c} value={v}")
        else:
            (self.absdev if dev == "abs" else self.main).emit(t, c, v)

    def _sync(self, dev):
        if self.dry:
            print("sync")
        else:
            (self.absdev if dev == "abs" else self.main).sync()

    def move(self, dx, dy):
        if not dx and not dy:
            return
        if self.dry:
            print(f"emit main type={EV_REL} dx={dx} dy={dy}; sync")
            return
        # Both axes plus one EV_SYN in a single write: that is one motion report,
        # which is smoother and half the syscalls of emitting the axes apart.
        data = b""
        if dx:
            data += self.main.pack(EV_REL, REL_X, dx)
        if dy:
            data += self.main.pack(EV_REL, REL_Y, dy)
        data += self.main.pack(EV_SYN, 0, 0)
        self.main.write(data)

    def key(self, code, val):
        self._emit("main", EV_KEY, code, val)
        self._sync("main")
        (self.pressed.add if val else self.pressed.discard)(code)

    def scroll(self, h, v):
        if v:
            self._emit("main", EV_REL, REL_WHEEL, v)
        if h:
            self._emit("main", EV_REL, REL_HWHEEL, h)
        self._sync("main")

    def position(self, x, y):
        if self.dry or self.absdev:
            x = max(0, min(ABS_MAX, x))
            y = max(0, min(ABS_MAX, y))
            if self.dry:
                print(f"emit abs type={EV_ABS} x={x} y={y}; sync")
                return
            # One write for the whole report, same as relative motion.
            self.absdev.write(
                self.absdev.pack(EV_ABS, ABS_X, x)
                + self.absdev.pack(EV_ABS, ABS_Y, y)
                + self.absdev.pack(EV_SYN, 0, 0)
            )

    def release_all(self):
        for code in list(self.pressed):
            self.key(code, 0)

    def close(self):
        for d in (self.main, self.absdev):
            if d:
                d.close()


class Clipboard:
    """Text clipboard via wl-clipboard (wl-copy / wl-paste)."""

    def __init__(self, enabled):
        self.enabled = bool(enabled and shutil.which("wl-copy") and shutil.which("wl-paste"))
        self.last = None

    def get(self):
        try:
            r = subprocess.run(["wl-paste", "--no-newline"], capture_output=True, timeout=2)
            if r.returncode != 0:
                return None
            return r.stdout.decode("utf-8")
        except (subprocess.SubprocessError, UnicodeDecodeError, OSError):
            return None

    def set(self, text):
        self.last = text
        try:
            subprocess.run(["wl-copy"], input=text.encode(), timeout=5,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (subprocess.SubprocessError, OSError):
            pass


class MotionState:
    """Drops out-of-order motion.

    TCP and UDP carry the same 32-bit sequence number, so a packet that arrives
    late on either channel cannot drag the cursor backwards.
    """

    def __init__(self):
        self.seq = None

    def take(self, seq):
        if self.seq is not None and ((seq - self.seq) & 0xFFFFFFFF) >= 0x80000000:
            return False
        self.seq = seq
        return True


UDP_FMT = ">8sIii"  # token, seq, x, y
UDP_SIZE = struct.calcsize(UDP_FMT)


def udp_motion_loop(udp, udp_token, peer_ip, out, motion, stop):
    """Unreliable, idempotent absolute positioning.

    A dropped or late datagram is simply superseded by the next one, so a relay
    stall costs a frame instead of blocking the TCP stream behind it.
    """
    while not stop.is_set():
        try:
            data, addr = udp.recvfrom(64)
        except socket.timeout:
            continue
        except OSError:
            break
        if addr[0] != peer_ip or len(data) != UDP_SIZE:
            continue
        tok, seq, x, y = struct.unpack(UDP_FMT, data)
        if tok != udp_token:
            continue
        if motion.take(seq):
            out.position(x, y)


def handle_line(out, clip, line, motion=None):
    parts = line.split()
    if not parts:
        return
    cmd = parts[0]
    if cmd == "M" and len(parts) == 3:
        out.move(int(parts[1]), int(parts[2]))
    elif cmd == "K" and len(parts) == 3:
        out.key(int(parts[1]), int(parts[2]))
    elif cmd == "S" and len(parts) == 3:
        out.scroll(int(parts[1]), int(parts[2]))
    elif cmd == "P" and len(parts) == 4:
        if motion is None or motion.take(int(parts[1])):
            out.position(int(parts[2]), int(parts[3]))
    elif cmd == "P" and len(parts) == 3:
        out.position(int(parts[1]), int(parts[2]))
    elif cmd == "R":
        out.release_all()
    elif cmd == "C" and len(parts) == 2 and clip.enabled:
        text = base64.b64decode(parts[1]).decode("utf-8")
        if len(text.encode()) <= MAX_CLIP and text != clip.last:
            clip.set(text)


def poll_clipboard(clip, send_line, stop):
    while not stop.wait(0.7):
        text = clip.get()
        if text and text != clip.last and len(text.encode()) <= MAX_CLIP:
            clip.last = text
            try:
                send_line("C " + base64.b64encode(text.encode()).decode())
            except OSError:
                return


def watch_clipboard(clip, send_line, stop):
    """Event-driven: wl-paste --watch runs a command only when the clipboard
    changes, so nothing wakes up while it is idle. Falls back to polling if
    --watch is unavailable."""
    cmd = ["wl-paste", "--watch", "sh", "-c", "base64 -w0; echo"]
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
    except OSError:
        return poll_clipboard(clip, send_line, stop)

    def reaper():
        stop.wait()
        proc.terminate()

    threading.Thread(target=reaper, daemon=True).start()
    for line in proc.stdout:
        try:
            text = base64.b64decode(line.strip()).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            continue  # empty or non-text clipboard (e.g. an image)
        if text and text != clip.last and len(text.encode()) <= MAX_CLIP:
            clip.last = text
            try:
                send_line("C " + base64.b64encode(text.encode()).decode())
            except OSError:
                break
    proc.wait()
    if not stop.is_set():  # --watch died on its own: fall back to polling
        poll_clipboard(clip, send_line, stop)


def install_signals(pairing, minutes):
    """SIGHUP -> fresh pairing code, so `systemctl --user reload glide` is the
    desktop menu's "new pairing code" action."""

    def on_hup(_signum, _frame):
        print("paired: " + (", ".join(sorted(pairing.devices)) or "none"), flush=True)
        code = pairing.new_code(minutes)
        print("PAIRING CODE: %s   (valid %d min)" % (code, minutes), flush=True)

    try:
        signal.signal(signal.SIGHUP, on_hup)
    except (ValueError, OSError):
        pass


def hmac_hex(secret, nonce):
    return hmac.new(secret.encode(), nonce.encode(), hashlib.sha256).hexdigest()


class Pairing:
    """Device pairing.

    The first connection is authorised with a short one-time code printed here.
    The client then hands over a long random device key, which is what every
    later connection uses. The code dies as soon as it is used (or expires), so
    it is not a reusable password.
    """

    def __init__(self):
        self.path = os.path.expanduser("~/.config/glide/paired.json")
        self.devices = {}
        self.code = None
        self.expires = 0.0
        self.load()

    def load(self):
        try:
            with open(self.path) as f:
                self.devices = json.load(f).get("devices", {}) or {}
        except (OSError, ValueError):
            self.devices = {}

    def save(self):
        d = os.path.dirname(self.path)
        os.makedirs(d, mode=0o700, exist_ok=True)
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"devices": self.devices}, f, indent=2)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)

    @property
    def code_path(self):
        return os.path.expanduser("~/.config/glide/pairing-code")

    def new_code(self, minutes=10):
        # No leading zero: a code shown or copied without it (a 6-digit code
        # formatted as a number by a menu, or typed by hand) would be a mismatch.
        self.code = str(secrets.randbelow(900_000) + 100_000)
        self.expires = time.time() + minutes * 60
        # Published for the desktop menu; it shows the code while it is fresh.
        try:
            d = os.path.dirname(self.code_path)
            os.makedirs(d, mode=0o700, exist_ok=True)
            tmp = self.code_path + ".tmp"
            with open(tmp, "w") as f:
                f.write(json.dumps({"code": self.code, "expires": int(self.expires)}))
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.code_path)
        except OSError:
            pass
        return self.code

    def clear_code(self):
        self.code = None
        try:
            os.unlink(self.code_path)
        except OSError:
            pass

    def code_valid(self):
        return bool(self.code) and time.time() < self.expires

    def verify(self, nonce, response):
        if self.code_valid():
            candidates = [self.code]
            # Also accept the code typed without a leading zero, for codes left
            # over from an older version that could generate one.
            try:
                if len(self.code) == 6 and self.code.startswith("0"):
                    candidates.append(str(int(self.code)))
            except ValueError:
                pass
            for cand in candidates:
                if hmac.compare_digest(response, hmac_hex(cand, nonce)):
                    return "pair"
        for key in self.devices.values():
            if hmac.compare_digest(response, hmac_hex(key, nonce)):
                return "key"
        return None

    def add(self, name, key):
        self.devices[name] = key
        self.save()
        self.clear_code()         # one-time


def handle_client(conn, out, clip, token, pairing):
    conn.settimeout(10)
    lock = threading.Lock()

    def send_line(s):
        with lock:
            conn.sendall((s + "\n").encode())

    nonce = secrets.token_hex(16)
    f = conn.makefile("r", encoding="utf-8", errors="replace")

    if token:
        # Legacy shared token: unchanged behaviour for existing setups.
        send_line("CHALLENGE " + nonce)
        reply = f.readline().strip()
        expected = "AUTH " + hmac_hex(token, nonce)
        if not hmac.compare_digest(reply.encode(), expected.encode()):
            print("authentication failed, dropping")
            return
        how = "token"
    else:
        mode = "key" if pairing.devices and not pairing.code_valid() else "pair"
        send_line("CHALLENGE %s %s" % (nonce, mode))
        reply = f.readline().strip()
        parts = reply.split()
        how = pairing.verify(nonce, parts[1]) if len(parts) == 2 and parts[0] == "AUTH" else None
        if how is None:
            print("authentication failed, dropping")
            return
        if how == "pair":
            # Acknowledge before reading KEY: the client waits for PAIRED before
            # it sends its key, so reading first would deadlock both sides.
            send_line("PAIRED")
            kp = f.readline().strip().split(None, 2)
            if len(kp) != 3 or kp[0] != "KEY" or len(kp[1]) < 32:
                print("pairing failed: bad key message")
                return
            pairing.add(kp[2][:64], kp[1])
            print("paired new device: %s" % kp[2][:64])
    # UDP motion channel. Mouse movement is latency-sensitive and loss-tolerant:
    # each packet carries an absolute, sequenced position, so sending it
    # unreliably means a relay stall costs a frame instead of blocking the TCP
    # stream behind it. Keys, buttons, scroll and clipboard stay on TCP.
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 16)
    udp.bind(("", 0))
    udp.settimeout(0.25)
    udp_port = udp.getsockname()[1]
    udp_token = secrets.token_bytes(8)
    motion = MotionState()
    peer_ip = conn.getpeername()[0]

    send_line("OK " + ("abs" if out.absdev else "rel")
              + " udp=%d %s" % (udp_port, udp_token.hex()))
    conn.settimeout(None)
    print("authenticated (motion over udp %d)" % udp_port)

    stop = threading.Event()
    threading.Thread(target=udp_motion_loop,
                     args=(udp, udp_token, peer_ip, out, motion, stop),
                     daemon=True).start()

    if clip.enabled:
        clip.last = clip.get()  # don't push whatever was already copied
        threading.Thread(target=watch_clipboard, args=(clip, send_line, stop),
                         daemon=True).start()
    try:
        for line in f:
            try:
                handle_line(out, clip, line, motion)
            except (ValueError, IndexError):
                pass
    except OSError:
        pass
    finally:
        stop.set()
        udp.close()
        out.release_all()  # never leave a key stuck down


def serve(out, clip, host, port, token, pairing):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(8)  # leave room for discovery probes; still one client at a time
    print(f"listening on {host}:{port} (clipboard sync: {'on' if clip.enabled else 'off'})")
    while True:
        conn, addr = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        # A laptop that sleeps or changes Tailscale paths can leave a half-open
        # connection behind. Without keepalive the kernel may keep it forever,
        # and since this server handles one client at a time, every new
        # connection then sits in the backlog unanswered ("busy" from the Mac).
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        for opt, value in (("TCP_KEEPIDLE", 15), ("TCP_KEEPINTVL", 5), ("TCP_KEEPCNT", 3)):
            if hasattr(socket, opt):
                conn.setsockopt(socket.IPPROTO_TCP, getattr(socket, opt), value)
        print("connection from", addr[0])
        try:
            handle_client(conn, out, clip, token, pairing)
        except OSError:
            pass
        finally:
            conn.close()
            print("disconnected")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=24800)
    ap.add_argument("--token", help="legacy shared token; omit to use device pairing")
    ap.add_argument("--reset-pairing", action="store_true",
                    help="forget every paired device, then exit")
    ap.add_argument("--forget", metavar="NAME",
                    help="forget one paired device by name, then exit")
    ap.add_argument("--pair-new", action="store_true",
                    help="show a fresh pairing code even if devices are already paired")
    ap.add_argument("--pair-minutes", type=int, default=10)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-abs", action="store_true", help="skip the absolute pointer device")
    ap.add_argument("--no-clipboard", action="store_true")
    args = ap.parse_args()

    pairing = Pairing()
    if args.reset_pairing:
        pairing.devices = {}
        pairing.save()
        print("paired devices forgotten; restart to get a pairing code")
        return
    if args.forget:
        if pairing.devices.pop(args.forget, None) is not None:
            pairing.save()
            print("forgot %s (restart with --pair-new to pair it again)" % args.forget)
        else:
            print("no paired device called %r" % args.forget)
            if pairing.devices:
                print("paired: " + ", ".join(sorted(pairing.devices)))
        return
    if args.token:
        print("auth: legacy shared token")
    else:
        if args.pair_new or not pairing.devices:
            pairing.new_code(args.pair_minutes)
        if pairing.devices:
            print("paired: " + ", ".join(sorted(pairing.devices)))
        if pairing.code_valid():
            print()
            print("  PAIRING CODE: %s   (valid %d min, enter it on the Mac)"
                  % (pairing.code, args.pair_minutes))
            print("  also written to ~/.config/glide/pairing-code")
            print()
        install_signals(pairing, args.pair_minutes)

    out = Output(dry=args.dry_run, use_abs=not args.no_abs)
    clip = Clipboard(not args.no_clipboard)
    try:
        serve(out, clip, args.host, args.port, args.token, pairing)
    except KeyboardInterrupt:
        pass
    finally:
        out.close()


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Linux receiver, v2 (stdlib only; clipboard needs wl-clipboard).

Replays mouse/keyboard events from the Mac through /dev/uinput and keeps the
clipboard in sync both ways. Works on Wayland (labwc) and X11.

Wire protocol (one text line per message, TCP):
  receiver -> sender   CHALLENGE <nonce>
  sender   -> receiver AUTH <hex hmac-sha256(token, nonce)>
  receiver -> sender   OK abs | OK rel   (capability of the absolute pointer)
  sender   -> receiver M <dx> <dy>       relative motion
                       P <x> <y>         absolute position, 0..32767 per axis
                       K <evdev> <0|1>   key / mouse button
                       S <h> <v>         scroll
                       R                 release every held key
  both ways            C <base64 utf8>   clipboard text

Run:   python3 receiver.py --token secret
Test:  python3 receiver.py --token secret --dry-run
"""
import argparse
import base64
import fcntl
import hashlib
import hmac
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


def handle_line(out, clip, line):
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


def handle_client(conn, out, clip, token):
    conn.settimeout(10)
    lock = threading.Lock()

    def send_line(s):
        with lock:
            conn.sendall((s + "\n").encode())

    nonce = secrets.token_hex(16)
    send_line("CHALLENGE " + nonce)
    f = conn.makefile("r", encoding="utf-8", errors="replace")
    reply = f.readline().strip()
    expected = "AUTH " + hmac.new(token.encode(), nonce.encode(), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(reply.encode(), expected.encode()):
        print("authentication failed, dropping")
        return
    send_line("OK " + ("abs" if out.absdev else "rel"))
    conn.settimeout(None)
    print("authenticated")

    stop = threading.Event()
    if clip.enabled:
        clip.last = clip.get()  # don't push whatever was already copied
        threading.Thread(target=watch_clipboard, args=(clip, send_line, stop),
                         daemon=True).start()
    try:
        for line in f:
            try:
                handle_line(out, clip, line)
            except (ValueError, IndexError):
                pass
    except OSError:
        pass
    finally:
        stop.set()
        out.release_all()  # never leave a key stuck down


def serve(out, clip, host, port, token):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(1)
    print(f"listening on {host}:{port} (clipboard sync: {'on' if clip.enabled else 'off'})")
    while True:
        conn, addr = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        print("connection from", addr[0])
        try:
            handle_client(conn, out, clip, token)
        except OSError:
            pass
        finally:
            conn.close()
            print("disconnected")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=24800)
    ap.add_argument("--token", required=True)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-abs", action="store_true", help="skip the absolute pointer device")
    ap.add_argument("--no-clipboard", action="store_true")
    args = ap.parse_args()
    out = Output(dry=args.dry_run, use_abs=not args.no_abs)
    clip = Clipboard(not args.no_clipboard)
    try:
        serve(out, clip, args.host, args.port, args.token)
    except KeyboardInterrupt:
        pass
    finally:
        out.close()


if __name__ == "__main__":
    main()

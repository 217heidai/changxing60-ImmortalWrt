#!/usr/bin/env python3
"""Run shell commands on the changxing60 over its USB CDC-ACM console (ttyGS0 getty).
usage: CHANGXING60_PASS=... changxing60-serial.py [--user U] [--port /dev/cu.usbmodem...] 'command; command'
(stdlib only; password via env only, never argv -- argv is world-readable in ps)"""
import argparse, glob, math, os, re, secrets, select, stat, sys, termios, time, tty

def open_port(want):
    ports = sorted(glob.glob('/dev/cu.usbmodem*'))
    if want:
        port = want
    elif not ports:
        sys.exit('no /dev/cu.usbmodem* port (is the changxing60 ACM function up?)')
    else:
        port = ports[-1]
        if len(ports) > 1:
            print(f'changxing60-serial: {len(ports)} usbmodem ports {ports}, using {port} '
                  f'(--port to choose another)', file=sys.stderr)
    try:
        if not stat.S_ISCHR(os.stat(port).st_mode):
            sys.exit(f'{port} is not a character device (serial port expected)')
    except OSError as e:
        sys.exit(f'cannot stat {port}: {e.strerror}')
    try:
        fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    except OSError as e:
        sys.exit(f'cannot open {port}: {e.strerror}')
    if not os.isatty(fd):
        os.close(fd)
        sys.exit(f'{port} is not a tty (serial port expected)')
    attrs = termios.tcgetattr(fd)
    tty.setraw(fd)
    attrs = termios.tcgetattr(fd)
    attrs[4] = attrs[5] = termios.B115200
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    return fd

def read_until(fd, needles, timeout):
    buf = b''
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except BlockingIOError:
                continue
            if not chunk:
                break  # EOF: USB unplugged; spinning to timeout burns CPU
            buf += chunk
            if any(n in buf for n in needles):
                return buf
    return buf

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--user', default='ubuntu')
    ap.add_argument('--port', help='serial device (default: last /dev/cu.usbmodem*)')
    ap.add_argument('--timeout', type=float, default=60,
                    help='seconds to wait for the command (must be > 0)')
    ap.add_argument('command')
    a = ap.parse_args()
    if not math.isfinite(a.timeout) or a.timeout <= 0:
        ap.error('--timeout must be a positive number of seconds')
    password = os.environ.get('CHANGXING60_PASS')
    fd = open_port(a.port)
    os.write(fd, b'\r')
    out = read_until(fd, [b'login:', b'$ ', b'# '], 10)
    if b'login:' in out:
        if not password:
            sys.exit('login required: set CHANGXING60_PASS (no default password)')
        os.write(fd, a.user.encode() + b'\r')
        out = read_until(fd, [b'assword:'], 10)
        if b'assword:' not in out:
            sys.exit('login failed: no password prompt after the user name')
        os.write(fd, password.encode() + b'\r')
        out = read_until(fd, [b'$ ', b'# ', b'login:'], 20)
        if b'$ ' not in out and b'# ' not in out:
            sys.exit('login failed: no shell prompt (wrong user/password?)')
    elif b'$ ' not in out and b'# ' not in out:
        sys.exit('no login or shell prompt on the serial port within 10s')
    # The marker carries the remote command's exit status ($? of the
    # last command in the string): without it a failed remote command
    # exited 0 here and callers chaining on $? saw success. The
    # marker is matched with its :<digits> suffix so command output
    # containing the bare marker text cannot fake completion.
    nonce = secrets.token_hex(8).encode()
    marker = b'__CHANGXING60_DONE_' + nonce + b'__'
    os.write(fd, b"stty -echo; " + a.command.encode() +
             b"; echo " + marker + b":$?\r")
    out = read_until(fd, [marker + b':'], a.timeout)
    # read_until stops at the colon; the digits and newline may still
    # be in flight, so read a little more for the whole line.
    pat = re.escape(marker) + rb':\d+\r?\n'
    if marker + b':' in out and not re.search(pat, out):
        out += read_until(fd, [b'\n'], 2)
    text = out.decode(errors='replace').replace('\r', '')
    m = re.search(re.escape(marker.decode()) + r':(\d+)\n', text)
    sys.stdout.write(text[:m.start()] if m else text.split(marker.decode())[0])
    if not m:
        sys.exit(f'command did not finish within {a.timeout:g}s (output above is partial)')
    rc = int(m.group(1))
    sys.exit(rc if rc <= 255 else 255)

if __name__ == '__main__':
    main()

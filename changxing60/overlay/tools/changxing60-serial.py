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
    saved = termios.tcgetattr(fd)
    tty.setraw(fd)
    attrs = termios.tcgetattr(fd)
    attrs[4] = attrs[5] = termios.B115200
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    return fd, saved

# Prompts are matched anchored at a line start and at the end of what has
# arrived: a bare b'$ ' anywhere in banner/output text used to read as a
# shell prompt and the command was typed into whatever was actually there.
LOGIN_RE = re.compile(rb'(?m)(?:^|\n)[^\n]*login: \Z')
PASS_RE = re.compile(rb'(?m)(?:^|\n)[^\n]*[Pp]assword: \Z')
SHELL_RE = re.compile(rb'(?m)(?:^|\n)[^\n]*[$#] \Z')
MAX_BUF = 1 << 20

def read_until(fd, patterns, timeout):
    buf = b''
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except BlockingIOError:
                continue
            if not chunk:
                break  # EOF: USB unplugged; spinning to timeout burns CPU
            buf += chunk
            if len(buf) > MAX_BUF:
                # Bounded: keep the tail (prompts/markers live there), a
                # spewing console must not grow this without limit.
                buf = buf[-MAX_BUF // 2:]
            if any(p.search(buf) for p in patterns):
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
    fd, saved = open_port(a.port)
    try:
        return run(fd, a, password)
    finally:
        # Restore the local tty settings we raw-ified, whatever happened.
        try:
            termios.tcsetattr(fd, termios.TCSANOW, saved)
        except OSError:
            pass
        os.close(fd)

def run(fd, a, password):
    os.write(fd, b'\r')
    out = read_until(fd, [LOGIN_RE, SHELL_RE], 10)
    if LOGIN_RE.search(out):
        if not password:
            sys.exit('login required: set CHANGXING60_PASS (no default password)')
        os.write(fd, a.user.encode() + b'\r')
        out = read_until(fd, [PASS_RE], 10)
        if not PASS_RE.search(out):
            sys.exit('login failed: no password prompt after the user name')
        os.write(fd, password.encode() + b'\r')
        out = read_until(fd, [SHELL_RE, LOGIN_RE], 20)
        if not SHELL_RE.search(out):
            sys.exit('login failed: no shell prompt (wrong user/password?)')
    elif not SHELL_RE.search(out):
        sys.exit('no login or shell prompt on the serial port within 10s')
    # The marker carries the remote command's exit status ($? of the
    # last command in the string): without it a failed remote command
    # exited 0 here and callers chaining on $? saw success. The
    # marker is matched with its :<digits> suffix so command output
    # containing the bare marker text cannot fake completion.
    nonce = secrets.token_hex(8).encode()
    marker = b'__CHANGXING60_DONE_' + nonce + b'__'
    # stty echo is restored on the device too. The marker is forced
    # onto its own line (printf leading \n): command output without
    # a trailing newline used to glue the marker mid-line, where the
    # ^-anchored pattern never matched and every such command timed
    # out. The extra blank line is stripped from the printed output
    # below by cutting at the marker line start minus that newline.
    os.write(fd, b"stty -echo; { " + a.command.encode() +
             b"; }; __rc=$?; stty echo; printf '\\n" + marker + b":%s\\n' \"$__rc\"\r")
    pat = re.compile(rb'(?m)^' + re.escape(marker) + rb':\d+\r?\n')
    out = read_until(fd, [pat], a.timeout)
    text = out.decode(errors='replace').replace('\r', '')
    m = re.search(r'(?m)^' + re.escape(marker.decode()) + r':(\d+)\n', text)
    if m:
        # Drop the one newline we forced before the marker; keep any
        # newline the command itself ended with.
        sys.stdout.write(text[:m.start() - 1] if m.start() and text[m.start() - 1] == '\n'
                         else text[:m.start()])
    else:
        sys.stdout.write(text.split(marker.decode())[0])
        # Echo is still off on the device (the stty echo after the
        # command never ran): interrupt the wedged command and
        # restore it, or the next console session is blind. Bounded
        # wait for the shell to take the line; failure is silent --
        # we are already reporting the timeout.
        try:
            os.write(fd, b'\x03stty echo\r')
            read_until(fd, [SHELL_RE], 2)
        except OSError:
            pass
        sys.exit(f'command did not finish within {a.timeout:g}s (output above is partial)')
    rc = int(m.group(1))
    sys.exit(rc if rc <= 255 else 255)

if __name__ == '__main__':
    main()

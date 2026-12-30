"""Linux one-shot SSH exec bridge. No PTY, shell input or persistent helper."""
import os
import pwd
import select
import socket
import struct
import subprocess
import sys
import tempfile

# sudo invokes this only for authentication. Its stdout goes to sudo alone.
ASKPASS = r"""#!/usr/bin/python3 -I
import os, socket, sys
with socket.socket(socket.AF_UNIX) as sock:
    sock.connect(os.path.dirname(__file__) + "/ask")
    sock.sendall(os.fsencode(sys.argv[1]) + b"\n")
    sock.shutdown(socket.SHUT_WR)
    line = sock.makefile("rb").readline(1024)
    if not line.endswith(b"\n"):
        sys.exit(1)
    sys.stdout.buffer.write(line)
"""

# The root side cannot read the askpass socket or SSH input through stdin.
# Its private pipe gets only the authorized operation, after a final recheck.
EXEC = r"""
import os, shlex, sys
if os.geteuid() != 0:
    sys.exit(1)
print(sys.argv[1], flush=True)
line = sys.stdin.buffer.readline()
if not line.endswith(b"\n"):
    sys.exit(1)
argv = shlex.split(line.decode("utf-8"))
os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
os.environ.pop("SUDO_ASKPASS", None)
print(sys.argv[2], flush=True)
try:
    os.execvp(argv[0], argv)
except FileNotFoundError:
    sys.exit(127)
except OSError:
    sys.exit(126)
"""


def control(event):
    print(nonce + ":" + event, flush=True)


def answer(listener, proc):
    with listener.accept()[0] as client:
        client.settimeout(5)
        pid, uid, _ = struct.unpack("3i", client.getsockopt(
            socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if uid != os.getuid():
            return False
        with open("/proc/%d/status" % pid) as status:
            if "PPid:\t%d\n" % proc.pid not in status:
                return False
        prompt = client.makefile("rb").read(512)
        if prompt != os.fsencode(nonce + ":" + login + "\n"):
            return False
        control("ask")
        line = sys.stdin.buffer.readline(1024)
        if not line.endswith(b"\n"):
            return False
        client.sendall(line)
        return True


def verify(proc, listener):
    asked = False
    pending = b""
    streams = [proc.stdout, proc.stderr, listener, sys.stdin]
    while True:
        ready = select.select(streams, [], [], 20)[0]
        if not ready or sys.stdin in ready:
            return False
        if listener in ready:
            if asked or not answer(listener, proc):
                return False
            asked = True
        if proc.stderr in ready and not os.read(proc.stderr.fileno(), 16384):
            streams.remove(proc.stderr)
        if proc.stdout in ready:
            block = os.read(proc.stdout.fileno(), 256)
            if not block:
                return False
            pending += block
            if not (nonce + ":root\n").encode().startswith(pending):
                return False
            if pending.endswith(b"\n"):
                # Discard any diagnostics still buffered by sudo/PAM.
                while proc.stderr in streams and select.select([proc.stderr], [], [], 0)[0]:
                    if not os.read(proc.stderr.fileno(), 16384):
                        break
                return True


def run(proc):
    control("ready")
    line = sys.stdin.buffer.readline()
    if not line.endswith(b"\n"):
        return 1
    while line:
        line = line[proc.stdin.write(line):]
    proc.stdin.close()
    if proc.stdout.readline(128) != (nonce + ":started\n").encode():
        return 1
    control("started")
    outputs = {proc.stdout: sys.stdout.buffer, proc.stderr: sys.stderr.buffer}
    while outputs:
        for stream in select.select(list(outputs), [], [])[0]:
            block = os.read(stream.fileno(), 32768)
            if not block:
                del outputs[stream]
            else:
                outputs[stream].write(block)
                outputs[stream].flush()
    return proc.wait()


def main():
    if (not sys.platform.startswith("linux") or
            pwd.getpwuid(os.getuid()).pw_name != login or
            not os.access("/usr/bin/sudo", os.X_OK)):
        control("unsupported")
        return 1
    with tempfile.TemporaryDirectory(prefix="a2s-", dir="/tmp") as folder:
        helper = folder + "/askpass"
        with open(helper, "x") as script:
            script.write(ASKPASS)
        os.chmod(helper, 0o700)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(folder + "/ask")
            listener.listen(1)
            args = ["/usr/bin/sudo", "-A", "-p", nonce + ":%p", "-u", "root",
                    "--", "/usr/bin/python3", "-IS", "-c", EXEC,
                    nonce + ":root", nonce + ":started"]
            proc = subprocess.Popen(args, env=dict(os.environ, SUDO_ASKPASS=helper),
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, bufsize=0)
            if not verify(proc, listener):
                proc.stdin.close()
                control("refused")
                return 1
    return run(proc)


nonce, login = sys.argv[1:]
try:
    sys.exit(main())
except Exception:
    sys.exit(1)

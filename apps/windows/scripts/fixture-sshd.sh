#!/usr/bin/env bash
# Isolated, unprivileged OpenSSH for the Windows PTY tests. EOF stops this instance.
set -euo pipefail
[[ $(id -u) != 0 && $1 =~ ^[0-9]+$ && $1 -gt 1024 ]] || exit 2
base=$(mktemp -d "$HOME/agent2ssh-w3.XXXXXXXX")
trap 'if [[ -n ${server:-} ]]; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -rf -- "$base"' EXIT
cd "$base"
ssh-keygen -q -t ed25519 -N '' -f host
ssh-keygen -q -t ed25519 -N '' -f client
cp client "$2"
forward=(-o DisableForwarding=yes)
subsystem=()
logging=(-o LogLevel=ERROR)
if [[ ${3:-} == sftp ]]; then
    [[ $4 == a || $4 == b ]] || exit 2
    printf 'fixture %s\n' "$4" > "w8-server-$4.txt"
    if [[ $4 == a ]]; then touch 'w8 literal\name.txt'; fi
    {
        printf 'log=%q\n' "$base/sftp-sshd.log"
        printf '%s\n' 'grep -c "Accepted publickey" "$log" || :'
    } > /tmp/a2s-sftp-login-count
    logging=(-o LogLevel=VERBOSE -E "$base/sftp-sshd.log")
    cat > "$base/sftp-fixture" <<'PY'
#!/usr/bin/env python3
import os
import subprocess
import threading
import time

# Slow only the file channel, so the UI test can reliably switch tabs
# before a genuine OpenSSH transfer finishes.
with subprocess.Popen(["/usr/lib/ssh/sftp-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as server:
    def copy(source, target):
        while data := os.read(source, 8192):
            time.sleep(len(data) / (192 * 1024))
            while data:
                data = data[os.write(target, data):]

    def stdin():
        try:
            copy(0, server.stdin.fileno())
        except BrokenPipeError:
            pass
        finally:
            server.stdin.close()

    threading.Thread(target=stdin, daemon=True).start()
    copy(server.stdout.fileno(), 1)
PY
    chmod +x "$base/sftp-fixture"
    subsystem=(-o "Subsystem=sftp $base/sftp-fixture")
fi
if [[ ${3:-} == management ]]; then
    cp client client.encrypted
    ssh-keygen -q -p -P '' -N fixture-key-pass -f client.encrypted >/dev/null
    cp client.encrypted "$2.encrypted"
    cp host.pub "$2.hostpub"
    {
        printf 'cd %q\n' "$base"
        cat <<'ROTATE'
set -euo pipefail
ssh-keygen -q -t ed25519 -N '' -f host.next
mv -- host.next host
mv -- host.next.pub host.pub
kill -HUP "$(cat pid)"
ROTATE
    } > /tmp/a2s-fixture-rotate
    forward=(-o AllowTcpForwarding=local -o "PermitOpen=127.0.0.1:$1")
fi
cat > probe.py <<'PY'
import os, sys, termios, tty
before = termios.tcgetattr(0)
try:
    tty.setraw(0)
    query = sys.argv[1] == "query"
    os.write(1, b"\x1b[6n" if query else b"RAW_READY")
    data = b""
    while not data.endswith(b"R" if query else b"\r"):
        data += os.read(0, 1)
    os.write(1, b"\r\nHEX=" + data.hex().encode() + b"\r\n")
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, before)
PY
cat > shell <<'SH'
#!/bin/bash
set -e
export HOME=$(dirname "$0") LANG=C.UTF-8 HISTFILE=/dev/null PS1='W3> ' INPUTRC=/dev/null
cd "$HOME"
export TMUX_TMPDIR="$HOME"
if [[ -n ${SSH_ORIGINAL_COMMAND:-} ]]; then exec /bin/bash --noprofile --norc -c "$SSH_ORIGINAL_COMMAND"; fi
exec /bin/bash --noprofile --norc -i
SH
chmod +x shell
prefix="$HOME/.cache/agent2ssh-w3"
daemon=/usr/sbin/sshd
options=()
if [[ ! -x $daemon ]]; then
    daemon="$prefix/usr/sbin/sshd"
    export LD_LIBRARY_PATH="$prefix/usr/lib/x86_64-linux-gnu"
    options=(-o "SshdSessionPath=$prefix/usr/lib/openssh/sshd-session" -o "SshdAuthPath=$prefix/usr/lib/openssh/sshd-auth")
fi
"$daemon" -D -e -f /dev/null -h "$base/host" -p "$1" -o "ListenAddress=${A2S_FIXTURE_LISTEN:-127.0.0.1}" \
    -o "PidFile=$base/pid" -o "AuthorizedKeysFile=$base/client.pub" \
    -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
    -o "AllowUsers=$(id -un)" -o "ForceCommand=$base/shell" \
    "${forward[@]}" "${subsystem[@]}" "${logging[@]}" "${options[@]}" &
server=$!
for i in {1..80}; do
    kill -0 "$server"
    if [[ -s $base/pid ]]; then
        echo "READY $(id -un)"
        read -r -t 900 || :
        exit 0
    fi
    sleep .05
done
exit 1

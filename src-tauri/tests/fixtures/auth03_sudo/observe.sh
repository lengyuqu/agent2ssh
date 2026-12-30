#!/usr/bin/env bash
# Run only via the network-disabled disposable fixture in README.md.
set -euo pipefail
export LC_ALL=C

if [[ ! -f /.dockerenv || $(id -u) != 0 || $(ls -1 /sys/class/net) != lo ]]; then
    printf 'AUTH-03 requires root inside a disposable Docker container with --network=none\n' >&2
    exit 2
fi

lab=$(mktemp -d /run/auth03.XXXXXX)
chmod 755 "$lab"
server_pid=
cleanup() {
    if [[ -n $server_pid ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf -- "$lab"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# These users exist only in the disposable container. The fixture uses the
# image's existing sudoers policy and assigns no account password.
useradd -m -s /bin/sh -G sudo auth03-login
useradd -m -s /bin/sh auth03-denied
useradd -m -s /bin/sh -G sudo auth03-expired
useradd -m -s /bin/sh auth03-target
chage -E 0 auth03-expired
logdir=/home/auth03-target/auth03-markers
install -d -o auth03-target -g auth03-target -m 700 "$logdir"
install -d -m 755 /opt/auth03 "$lab/authorized" /run/sshd
cat > /opt/auth03/probe <<'PROBE'
#!/bin/sh
set -eu
case "${1-}" in
    sd01-root|sd02-noninteractive|sd02-no-tty|sd03-denied|sd03-expired|sd05-cancel|sd05-expire|sd05-disconnect|sd05-post-start|sd06-no-tty|sd06-tty|sd06-sudo) ;;
    *) exit 64 ;;
esac
printf 'start user=%s uid=%s\n' "$(id -un)" "$(id -u)" >> "/home/auth03-target/auth03-markers/$1"
printf 'target=%s\n' "$(id -un)"
case "$1" in
    sd05-post-start) sleep 5 ;;
    sd06-no-tty|sd06-sudo) cat ;;
esac
case "$1" in
    sd06-no-tty|sd06-tty|sd06-sudo)
        printf '[sudo] password for auth03-login: \n' >&2
        exit 1
        ;;
esac
PROBE
chmod 755 /opt/auth03/probe

ssh-keygen -q -t ed25519 -N '' -f "$lab/host"
ssh-keygen -q -t ed25519 -N '' -f "$lab/client"
for account in auth03-login auth03-denied auth03-expired auth03-target; do
    install -m 644 "$lab/client.pub" "$lab/authorized/$account"
done
awk '{print "[127.0.0.1]:24203 " $1 " " $2}' "$lab/host.pub" > "$lab/known_hosts"

cat > "$lab/sshd.conf" <<CONFIG
ListenAddress 127.0.0.1
Port 24203
HostKey $lab/host
PidFile $lab/sshd.pid
AuthorizedKeysFile $lab/authorized/%u
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
PermitRootLogin no
AllowUsers auth03-login auth03-denied auth03-expired auth03-target
DisableForwarding yes
PermitUserEnvironment no
PermitUserRC no
PrintMotd no
LogLevel VERBOSE
CONFIG
/usr/sbin/sshd -t -f "$lab/sshd.conf"
/usr/sbin/sshd -D -e -f "$lab/sshd.conf" >"$lab/sshd.log" 2>&1 &
server_pid=$!

ssh_options=(
    -F /dev/null -p 24203 -i "$lab/client"
    -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none
    -o "UserKnownHostsFile=$lab/known_hosts" -o GlobalKnownHostsFile=/dev/null
    -o StrictHostKeyChecking=yes -o ConnectTimeout=2 -o LogLevel=ERROR
)
for _ in {1..50}; do
    if grep -Fq 'Server listening on 127.0.0.1 port 24203.' "$lab/sshd.log"; then
        break
    fi
    if ! kill -0 "$server_pid" 2>/dev/null; then break; fi
    sleep 0.1
done
grep -Fq 'Server listening on 127.0.0.1 port 24203.' "$lab/sshd.log" ||
    { cat "$lab/sshd.log" >&2; exit 2; }

printf '%s\n' '--- environment ---'
uname -srmo
sed -n '/^PRETTY_NAME=/p' /etc/os-release
ssh -V 2>&1
sudo -V | awk '/^(Sudo version|Sudoers policy plugin version|Authentication timestamp timeout|Type of authentication timestamp record|Always run commands in a pseudo-tty|PAM service name to use: sudo$)/'
printf 'configured policy: '
grep -Ex '%sudo[[:space:]]+ALL=\(ALL:ALL\) ALL' /etc/sudoers
if [[ -z $(sudo -l -U auth03-login -u auth03-target -- /opt/auth03/probe sd02-noninteractive) ]]; then
    printf 'Fixture policy authorization could not be confirmed\n' >&2
    exit 2
fi

passes=0
failures=0
result() {
    local case_id=$1 expect_status=$2 status=$3 expect_starts=$4
    local starts=0 verdict=PASS
    if [[ -f $logdir/$case_id ]]; then
        starts=$(wc -l <"$logdir/$case_id")
    fi
    if [[ $status != "$expect_status" || $starts -ne $expect_starts ]]; then
        verdict=FAIL
        failures=$((failures + 1))
    else
        passes=$((passes + 1))
    fi
    printf '%s %s status=%s (expected %s) starts=%s (expected %s)\n' \
        "$verdict" "$case_id" "$status" "$expect_status" "$starts" "$expect_starts"
    if [[ -f $logdir/$case_id ]]; then cat "$logdir/$case_id"; fi
}

rc=0
# Redirections intentionally belong to the observer, not the target process.
# shellcheck disable=SC2024
sudo -n -u auth03-target -- /opt/auth03/probe sd01-root </dev/null >"$lab/out" 2>"$lab/err" || rc=$?
result sd01-root 0 "$rc" 1
grep -Fx 'target=auth03-target' "$lab/out"
test ! -s "$lab/err"

rc=0
ssh "${ssh_options[@]}" -T auth03-login@127.0.0.1 \
    sudo -n -u auth03-target -- /opt/auth03/probe sd02-noninteractive \
    </dev/null >"$lab/out" 2>"$lab/err" || rc=$?
result sd02-noninteractive 1 "$rc" 0
grep -F 'a password is required' "$lab/err"
test ! -s "$lab/out"

rc=0
ssh "${ssh_options[@]}" -T auth03-login@127.0.0.1 \
    sudo -u auth03-target -- /opt/auth03/probe sd02-no-tty \
    </dev/null >"$lab/out" 2>"$lab/err" || rc=$?
result sd02-no-tty 1 "$rc" 0
grep -F 'a terminal is required' "$lab/err"
test ! -s "$lab/out"

rc=0
ssh "${ssh_options[@]}" -T auth03-denied@127.0.0.1 \
    sudo -n -u auth03-target -- /opt/auth03/probe sd03-denied \
    </dev/null >"$lab/out" 2>"$lab/err" || rc=$?
result sd03-denied 1 "$rc" 0
grep -Ei 'not allowed|not in the sudoers|a password is required' "$lab/err"
test ! -s "$lab/out"
policy_rc=0
sudo -l -U auth03-denied -u auth03-target -- /opt/auth03/probe sd03-denied >/dev/null 2>&1 || policy_rc=$?
if [[ $policy_rc != 1 ]]; then
    printf 'Unexpected sudoers authorization for the denied user\n' >&2
    exit 1
fi
printf 'Observer policy query for this exact command: status=%s (denied).\n' "$policy_rc"

rc=0
ssh "${ssh_options[@]}" -T auth03-expired@127.0.0.1 \
    sudo -n -u auth03-target -- /opt/auth03/probe sd03-expired \
    </dev/null >"$lab/out" 2>"$lab/err" || rc=$?
result sd03-expired 255 "$rc" 0
grep -Ei 'PAM:|account.*expired|expired.*account' "$lab/sshd.log"
test ! -s "$lab/out"

# Keep the SSH client input open without writing any bytes. Prompt text is
# an observation cue for stopping the test, never a credential trigger.
mkfifo "$lab/no-input"
exec 3<>"$lab/no-input"

await_observation() {
    local marker=$1 child=$2
    for _ in {1..50}; do
        if grep -Fq -- "$marker" "$lab/out"; then return; fi
        if ! kill -0 "$child" 2>/dev/null; then break; fi
        sleep 0.1
    done
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    printf 'Expected observation missing: %s\n' "$marker" >&2
    return 1
}

close_waiting_client() {
    local case_id=$1 signal=$2 expect_status=$3 child status=0
    ssh "${ssh_options[@]}" -tt auth03-login@127.0.0.1 \
        sudo -u auth03-target -- /opt/auth03/probe "$case_id" \
        <&3 >"$lab/out" 2>"$lab/err" &
    child=$!
    await_observation '[sudo] password for auth03-login:' "$child"
    test ! -e "$logdir/$case_id"
    kill -s "$signal" "$child"
    wait "$child" 2>/dev/null || status=$?
    result "$case_id" "$expect_status" "$status" 0
    printf 'Observed on PTY before client termination: '
    tr -d '\r' <"$lab/out"
    printf '\n'
}
close_waiting_client sd05-cancel TERM 255
close_waiting_client sd05-disconnect KILL 137

rc=0
timeout --foreground 3s ssh "${ssh_options[@]}" -tt auth03-login@127.0.0.1 \
    sudo -u auth03-target -- /opt/auth03/probe sd05-expire \
    <&3 >"$lab/out" 2>"$lab/err" || rc=$?
result sd05-expire 124 "$rc" 0
grep -F '[sudo] password for auth03-login:' "$lab/out"

rc=0
ssh "${ssh_options[@]}" -T auth03-target@127.0.0.1 \
    /opt/auth03/probe sd05-post-start </dev/null >"$lab/out" 2>"$lab/err" &
child=$!
await_observation 'target=auth03-target' "$child"
kill -KILL "$child"
wait "$child" 2>/dev/null || rc=$?
result sd05-post-start 137 "$rc" 1
printf 'Remote exit status unavailable to interrupted client; server-side marker is fixture-only.\n'

printf 'alpha\000beta\n\n' >"$lab/business-input"
printf 'target=auth03-target\n' >"$lab/expected-out"
cat "$lab/business-input" >>"$lab/expected-out"
printf '[sudo] password for auth03-login: \n' >"$lab/expected-err"

rc=0
ssh "${ssh_options[@]}" -T auth03-target@127.0.0.1 \
    /opt/auth03/probe sd06-no-tty <"$lab/business-input" >"$lab/out" 2>"$lab/err" || rc=$?
result sd06-no-tty 1 "$rc" 1
cmp "$lab/expected-out" "$lab/out"
cmp "$lab/expected-err" "$lab/err"
printf 'No SSH PTY: binary stdin and trailing LF preserved, stderr separate.\n'

rc=0
ssh "${ssh_options[@]}" -tt auth03-target@127.0.0.1 \
    /opt/auth03/probe sd06-tty </dev/null >"$lab/out" 2>"$lab/err" || rc=$?
result sd06-tty 1 "$rc" 1
grep -F '[sudo] password for auth03-login:' "$lab/out" | tr -d '\r'
if grep -Fq '[sudo] password for auth03-login:' "$lab/err"; then exit 1; fi
printf 'SSH PTY: business stderr arrives on stdout.\n'

rc=0
# Capture the test account's streams in the observer and keep its input read-only.
# shellcheck disable=SC2024
sudo -n -u auth03-target -- /opt/auth03/probe sd06-sudo \
    <"$lab/business-input" >"$lab/out" 2>"$lab/err" || rc=$?
result sd06-sudo 1 "$rc" 1
cmp "$lab/expected-out" "$lab/out"
cmp "$lab/expected-err" "$lab/err"
printf 'Root-to-target sudo control: binary stdin and trailing LF preserved, stderr separate.\n'

# Re-read counters after the last SSH operation as well as at interruption.
for case_id in sd05-cancel sd05-disconnect sd05-expire; do
    test ! -e "$logdir/$case_id"
done
printf 'AUTH-03 observation checks: %s passed, %s failed\n' "$passes" "$failures"
test "$failures" -eq 0

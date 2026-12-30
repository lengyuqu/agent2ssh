#!/bin/sh
set -eu

umask 077
mkdir -p /run/sshd
mkdir -m 0700 /run/auth04/keys
mkdir -m 1777 /run/auth04/observations
ssh-keygen -q -t ed25519 -N '' -f /run/auth04/keys/host
ssh-keygen -q -t ed25519 -N '' -f /run/auth04/keys/login
install -m 0644 /run/auth04/keys/login.pub /run/auth04/authorized_keys
printf '[127.0.0.1]:21404 %s\n' "$(cat /run/auth04/keys/host.pub)" > /run/auth04/keys/known_hosts
exec /usr/sbin/sshd -D -e -f /etc/auth04_sshd_config

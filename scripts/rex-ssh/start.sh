#!/bin/bash
set -euo pipefail
mkdir -p /run/sshd /etc/ssh/hostkeys /home/dev/.ssh /home/dev/.local/state/rex
if [ ! -f /etc/ssh/hostkeys/ssh_host_ed25519_key ]; then
    ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/hostkeys/ssh_host_ed25519_key
fi
cp /setup/client.pub /home/dev/.ssh/authorized_keys
chmod 700 /home/dev/.ssh
chmod 600 /home/dev/.ssh/authorized_keys
chown -R dev:dev /home/dev
: > /home/dev/init.lua
export REX_SERVER=unix:///tmp/rex.sock
runuser -u dev -- rex server run --listen unix:///tmp/rex.sock --state-dir /home/dev/.local/state/rex --config /home/dev/init.lua &
rex_pid=$!
/usr/sbin/sshd -D -e &
ssh_pid=$!
trap 'kill "$rex_pid" "$ssh_pid" 2>/dev/null || true; wait || true' EXIT TERM INT
wait -n "$rex_pid" "$ssh_pid"

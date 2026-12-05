#!/bin/sh
# Own the server and all sessions used by the test; never autostart a user server.
set -eu
rex_bin=${REX_BIN:-rex}
rex_test_dir=$(mktemp -d /tmp/attyx-rex-test.XXXXXX)
rex_pid=
cleanup() {
    if [ -n "$rex_pid" ]; then
        kill "$rex_pid" 2>/dev/null || true
        wait "$rex_pid" 2>/dev/null || true
    fi
    rm -rf "$rex_test_dir"
}
trap cleanup EXIT HUP INT TERM
: > "$rex_test_dir/init.lua"
"$rex_bin" server run --listen "unix://$rex_test_dir/socket" --state-dir "$rex_test_dir/state" --config "$rex_test_dir/init.lua" --restore=false >"$rex_test_dir/server.log" 2>&1 &
rex_pid=$!
for attempt in 1 2 3 4 5; do
    [ ! -S "$rex_test_dir/socket" ] || break
    sleep 1
done
if [ ! -S "$rex_test_dir/socket" ]; then
    cat "$rex_test_dir/server.log"
    exit 1
fi
if ! ATTYX_REX_TEST_SOCKET="$rex_test_dir/socket" zig build test-rex --summary all "$@"; then
    cat "$rex_test_dir/server.log"
    exit 1
fi
zig build "$@"
python3 scripts/test-rex-controls.py zig-out/bin/attyx "$rex_bin" "$rex_test_dir/socket"

python3 scripts/test-rex-servers.py zig-out/bin/attyx "$rex_bin"

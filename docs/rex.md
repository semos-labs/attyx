# Rex sessions

Attyx on macOS and Linux can connect to a Rex server and display its terminals
using Attyx's native engine. Rex sessions appear alongside local sessions in the
session picker with a white dinosaur icon on the right, before agent indicators. The
active session uses the same left-side dot as local sessions.

## Connect

1. Enable Attyx sessions if they are disabled (`[sessions] enabled = true` in
   `attyx.toml`). Open **Session picker** from the command palette.
2. Select **+ New Rex session…**, then choose an existing server or **+ Connect new server…**.
   For a new server, enter an endpoint:
   - Remote: `ssh://build/home/me/.local/run/rex.sock`
   - Local: `unix:///absolute/path/to/rex.sock`
3. After connecting (and authenticating if needed), enter a session name and press
   Enter to create and open it. Escape goes back a step.

In the server picker, select a server and press **Ctrl-R** to give it a name.
Enter saves; Escape cancels. Names appear in the server picker and beside its
sessions, and persist across restarts. Renaming changes only Attyx’s local label.

**+ New session** still creates a local session directly. Existing remote sessions
remain available in the main picker.

Use the actual Unix socket configured for your Rex server. The SSH hostname can
be an alias in `~/.ssh/config`, including its username, port, jump host and key.
The account must have access to the remote socket. Attyx uses system OpenSSH with
host-key verification and your SSH keys or agent. Passwords and encrypted-key
passphrases appear in a masked SSH prompt. An unknown host requires explicit
confirmation of its fingerprint; a changed host key is rejected. Escape cancels
authentication. Credentials are never saved in Attyx connection settings. It does not start or
install a Rex server. See the [Rex documentation](https://www.superlogical.com/rex/docs/what-is-rex)
for server setup.

Up to eight servers can be connected in one window. The picker shows the host
next to each remote session. Endpoints and the last selected session are saved in
`rex.json` (`rex-dev.json` in development builds) inside Attyx’s state directory,
with owner-only permissions. Attyx restores them on restart. Use **New Rex session…** to choose a server each time; `attyx rex servers` lists them
`attyx rex server-rename <endpoint> <name>` renames one,
and `attyx rex forget <endpoint>` disconnects and removes a saved connection.

## Working in a remote session

Keyboard input, paste, terminal resizing, tab and pane focus, new/closed tabs,
splits, pane closing, zoom and tab ordering operate on the Rex session. Rex
windows become Attyx tabs; floating layers appear as additional tabs labelled
“(floating)”. Floating tabs cannot be reordered independently of their Rex window.
Attaching takes ownership of the session's terminal blocks so Attyx can resize
them. Another client can subsequently take ownership back.

Select a local session or detach in the picker to leave Rex. Remote processes
keep running when you switch away or close Attyx. Closing a remote pane or tab
explicitly closes it on the server. Use **+ New Rex session…** to choose a server and create a
remote session, Ctrl-R to rename one, and Ctrl-X followed
by confirmation to delete it. Moving a tab offers other sessions on the same
server and preserves its running programs. **New session** creates a local
session. Local daemon IPC session IDs are not Rex IDs.

Interrupted data streams attempt offset-based resumption and fall back to a fresh
snapshot. Lost control/SSH connections retry with backoff and restore the selected
session. Input and mutations entered while disconnected are rejected and never
replayed. An interrupted `--wait` reports failure because its command may still
be running. Authentication failures require a new connection attempt.

## CLI, IPC and MCP

All three interfaces use the same Rex worker and native terminal engines as the
picker. Connect and attach wait for the connection and snapshots to become ready;
errors return to the caller. If SSH needs user input, connect returns
`authentication_required: true`; `rex status` includes the prompt and its ID.
Respond through the native prompt or pipe `{ "id": ID, "answer": "..." }` JSON
to `attyx rex auth -`; a null answer cancels. Avoid placing secrets in shell
arguments. No separate Rex executable is needed at runtime.

```sh
attyx rex connect ssh://build/home/me/.local/run/rex.sock
attyx rex list
attyx rex attach session:YOUR-SESSION-ID
pane=$(attyx split v --cmd 'make test')
attyx get-text -p "$pane"
attyx send-keys -p "$pane" '{C-c}'
attyx rex status
attyx rex detach
```

Use `--target PID` to select a window. `rex list` and `rex status` return JSON.
After attaching, ordinary tab, split, focus, send-keys and get-text commands act
on Rex. New tabs and splits return the created pane's IPC ID. IDs survive layout
reordering and closed IDs are not reused. Numeric `--session` continues to target
local daemon sessions; use the string ID from `rex list` with `rex attach` for Rex.

The stdio and HTTP MCP servers expose `rex_connect`, `rex_list`, `rex_attach`,
`rex_detach`, `rex_status`, `rex_auth`, `rex_create`, `rex_rename`, `rex_delete`,
`rex_move`, `rex_resize`, `rex_servers`, `rex_server_rename`, and `rex_forget`. Their schemas are
available through `tools/list`. IPC message types are `0x53`–`0x5F` in that wire
order: connect, list, attach, detach, status, auth, create, rename, delete, move,
resize, servers, forget. All use the same worker as the picker.

```sh
attyx rex create build
attyx rex rename session:ID 'Build work'
attyx rex move session:DESTINATION
attyx rex resize '{"before":2147483648,"after":2147483649,"direction":"horizontal","ratio":0.65}'
attyx split rotate
attyx run 'make test' --wait
attyx send-image /path/to/screenshot.png
attyx popup 'htop' --width 80 --height 70
```

Remote `--wait` starts the command directly, waits asynchronously, returns its
exit status, captures terminal text, and closes its pane. Capture includes stderr
and terminal screen edits; it is not byte-exact stdout. Images are uploaded to
the remote machine before Rex pastes their remote paths (64 MiB per file).
Popups create Rex floating layers, using the same floating-tab representation
as externally created layers.

Dragging split borders and using pane-resize shortcuts saves the proportions on
Rex, so they survive layout updates and reconnects. Window resizing also resizes
the remote terminals.

## Compatibility

This implementation negotiates Rex API revision **31**, terminal data protocol
**rex.data.terminal.v1**, and Ghostty snapshot version **1**. Snapshot decoding is
native Zig, with no libghostty runtime dependency. It restores screen contents,
scrollback, alternate screen, cursor, supported terminal modes, styles, hyperlinks,
palette, parser continuation and Kitty image data before accepting live output.
Checksums, dimensions, record order and allocation limits are validated before a
new terminal engine is committed.

Rendering and subsequent escape-sequence handling retain Attyx's terminal
capabilities. This is not complete Ghostty emulation: animated images display the
snapshot's current frame, and terminal modes Attyx does not implement remain
unsupported. Image pixel offsets are restored. Floating layers are represented
as tabs rather than overlapping windows. These are native-engine/UI parity
limits. Limits are eight servers per window, 32 sessions per server, 16 tabs,
32 terminal blocks and 8 panes per tab. Oversized session lists/layouts fail
explicitly. Non-terminal block flavors are not supported.

## Tests

Requires Zig 0.15.2 and the normal platform build dependencies. Linux also needs
`libxrandr-dev`; tests run without a display.

```sh
zig build test --summary all
python3 scripts/fetch-rex-test.py /tmp/attyx-rex-server
REX_BIN=/tmp/attyx-rex-server/rex sh scripts/test-rex.sh
zig build
```

The fetch script verifies platform-specific SHA-256 hashes of Rex snapshot
`12ce71760c4761c2025b5007fee631df9ff88044` (1.0.2-snapshot.3024). The harness owns an
isolated server and temporary state; it never connects to a user's running server.
Both macOS and Linux CI run the full headless suite, live integration suite and
application build.

Coverage includes independent upstream snapshot fixtures, malformed/truncated
records, allocation failures, fragmented WebSocket frames, masking and ping/pong,
nonce-authenticated resize/theme messages, stream resumption, native terminal
output, session discovery, ownership, external layout changes, tabs/splits,
reattachment, stale-input isolation, stable pane IDs, and picker navigation/rendering.
The real headless app is also exercised through CLI, raw IPC and MCP for connect,
attach, input, capture, split/tab creation, rename, zoom, targeted close, detach
and reattachment. The two live
tests skip in the ordinary suite and run in the isolated-server harness.

For an SSH integration run, point `ATTYX_REX_TEST_SOCKET` at a local Unix forward
to an isolated server, and `ATTYX_REX_TEST_ENDPOINT` at its `ssh://host/socket`
endpoint, then run `zig build test-rex --summary all`. Both addresses must reach
the same server. This tests discovery and RPC over one connection and the native
worker over a separately established, host-key-verified SSH tunnel.

### SSH and restart tests

The isolated Ubuntu fixture uses the checksum-pinned official server and fresh
throwaway credentials. It does not use or modify your SSH configuration:

```sh
python3 scripts/rex-ssh-fixture.py /tmp/attyx-ssh-test
python3 scripts/test-rex-auth.py zig-out/bin/attyx /tmp/attyx-ssh-test
python3 scripts/test-rex-recovery.py zig-out/bin/attyx /tmp/attyx-ssh-test
```

The fixture prints its container name and records its private network in
`fixture.json`. Remove that container and network after testing, then delete the
fixture directory. Authentication tests cover keys, encrypted keys, passwords,
wrong credentials, unknown and changed hosts, cancellation, and secret-free
application logs. Recovery restarts only that fixture and checks session
restoration and rejection of disconnected input. Linux CI runs these tests;
both OS jobs run the unit, live protocol, controls, and two-server restart tests.

#!/usr/bin/env python3
"""Exercise the real app's shared Rex controls through CLI, IPC and MCP."""
import json
import os
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request


def run(argv, env, input=None, check=True, timeout=35):
    return subprocess.run(argv, env=env, input=input, text=True, capture_output=True,
                          check=check, timeout=timeout)


def main():
    attyx, rex, server_socket = sys.argv[1:4]
    attyx = str(Path(attyx).resolve())
    base_env = os.environ.copy()
    rex_args = [rex, "--autostart=false", "--server", "unix://" + server_socket, "api", "call"]

    def rpc(method, args):
        return json.loads(run(rex_args + [method, json.dumps(args)], base_env).stdout)

    created = rpc("session.create", {
        "label": "attyx-controls-test",
        "initial_windows": [{"layout": {"block": {"flavor": "com.superlogical.terminal.shell"}}}],
    })
    session_id = created["session_id"]
    try:
        with tempfile.TemporaryDirectory(prefix="attyx-rex-controls-", dir="/tmp") as tmp:
            env = base_env | {"XDG_STATE_HOME": tmp, "ATTYX_STATE_SUFFIX": "-rex-test"}
            env.pop("ATTYX_PID", None)
            config = Path(tmp) / "config.toml"
            with socket.socket() as port_probe:
                port_probe.bind(("127.0.0.1", 0))
                port = port_probe.getsockname()[1]
            config.write_text(f"[sessions]\nenabled = true\n[mcp]\nenabled = true\nhost = '127.0.0.1'\nport = {port}\n")
            with (Path(tmp) / "app.log").open("w+") as log:
                app = subprocess.Popen([attyx, "--headless", "--config", str(config)],
                                       env=env, stdout=log, stderr=log)
                env["ATTYX_PID"] = str(app.pid)

                def cli(*args, check=True):
                    return run([attyx, "--target", str(app.pid), *args], env, check=check)

                def mcp(name, args=None, method="tools/call"):
                    params = {"name": name, "arguments": args or {}} if method == "tools/call" else {}
                    request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
                    result = json.loads(run([attyx, "mcp"], env, json.dumps(request) + "\n").stdout)
                    assert "error" not in result, result
                    result = result["result"]
                    assert not result.get("isError"), result
                    return result["content"][0]["text"] if "content" in result else result

                def wait_text(pane, marker):
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline:
                        text = mcp("get_text", {"pane": pane})
                        if marker in text:
                            return
                        time.sleep(0.05)
                    raise AssertionError(f"missing output marker {marker!r}: {text!r}")

                def wire(kind, payload=b""):
                    paths = list(Path(tmp).rglob(f"ctl-{app.pid}*.sock"))
                    assert len(paths) == 1, paths
                    with socket.socket(socket.AF_UNIX) as sock:
                        sock.settimeout(20)
                        sock.connect(str(paths[0]))
                        sock.sendall(struct.pack("<IB", len(payload), kind) + payload)

                        def read(size):
                            data = b""
                            while len(data) < size:
                                chunk = sock.recv(size - len(data))
                                assert chunk, "unexpected IPC EOF"
                                data += chunk
                            return data

                        size, response = struct.unpack("<IB", read(5))
                        data = read(size).decode()
                        assert response == 0xA0, data
                        return data

                try:
                    deadline = time.monotonic() + 15
                    while time.monotonic() < deadline:
                        if app.poll() is not None:
                            raise AssertionError("headless app exited during startup")
                        if cli("rex", "status", check=False).returncode == 0:
                            break
                        time.sleep(0.1)
                    tools = mcp("", method="tools/list")["tools"]
                    assert {"rex_connect", "rex_list", "rex_attach", "rex_detach", "rex_status", "rex_auth", "rex_create", "rex_rename", "rex_delete", "rex_move", "rex_resize", "rex_servers", "rex_forget"} <= {t["name"] for t in tools}
                    endpoint = env.get("ATTYX_REX_TEST_ENDPOINT", "unix://" + server_socket)
                    assert json.loads(cli("rex", "connect", endpoint).stdout)["connected"]
                    listed = json.loads(mcp("rex_list"))
                    assert any(s["id"] == session_id for s in listed), listed
                    assert json.loads(mcp("rex_attach", {"session_id": session_id}))["attached"]
                    request = urllib.request.Request(f"http://127.0.0.1:{port}/mcp", data=json.dumps({
                        "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                        "params": {"name": "rex_status", "arguments": {}},
                    }).encode(), headers={"Content-Type": "application/json"})
                    with urllib.request.urlopen(request, timeout=20) as response:
                        http_result = json.load(response)["result"]
                    assert not http_result.get("isError"), http_result
                    assert json.loads(http_result["content"][0]["text"])["session_id"] == session_id
                    first = int(re.search(r"pane:(\d+)", cli("list").stdout)[1])
                    assert first >= 0x80000000
                    # Preserve printf escapes through send-keys' own escape decoder.
                    cli("send-keys", r"PS1='$ '; printf '\\033[2J\\033[HCLI_%s\\n' NATIVE_OK{Enter}", "-p", str(first))
                    wait_text(first, "CLI_NATIVE_OK")
                    assert "CLI_NATIVE_OK" in wire(0x48, struct.pack("<I", first))
                    split = int(cli("split", "v", "--cmd", "printf 'SPLIT_%s\\n' OK").stdout)
                    wait_text(split, "SPLIT_OK")
                    assert split != first
                    change = {"before": first, "after": split, "direction": "horizontal", "ratio": 0.6723}
                    assert json.loads(mcp("rex_resize", {"change": json.dumps(change)}))["resized"]
                    view = rpc("session.view", {"session_id": session_id})
                    assert abs(view["windows"][0]["layers"][0]["layout"]["split"]["ratio"] - 0.6723) < 0.0001
                    cli("split", "rotate")
                    cli("split", "rotate")
                    destination = json.loads(cli("rex", "create", "temporary").stdout)["session_id"]
                    try:
                        mcp("rex_rename", {"session_id": destination, "name": "renamed"})
                        assert any(s["label"] == "renamed" for s in json.loads(cli("rex", "list").stdout))
                        moving = int(mcp("tab_create", {"command": "printf 'TRANSFER_%s\\n' OK"}))
                        wait_text(moving, "TRANSFER_OK")
                        mcp("rex_move", {"session_id": destination})
                        cli("rex", "attach", destination)
                        wait_text(moving, "TRANSFER_OK")
                        cli("rex", "attach", session_id)
                    finally:
                        cli("rex", "delete", destination)
                    mcp("tab_rename", {"name": "Rex automation"})
                    assert "Rex automation" in cli("list").stdout
                    wire(0x4A, struct.pack("<I", first))
                    assert "zoomed" in cli("list").stdout
                    wire(0x4A, struct.pack("<I", first))
                    tab = int(mcp("tab_create", {"command": "printf 'MCP_%s\\n' OK"}))
                    wait_text(tab, "MCP_OK")
                    cli("split", "close", "-p", str(split))
                    assert cli("send-keys", "wrong", "-p", str(split), check=False).returncode != 0
                    wait_text(first, "CLI_NATIVE_OK")
                    assert not json.loads(mcp("rex_detach"))["attached"]
                    assert not json.loads(wire(0x57))["active"]
                    cli("rex", "attach", session_id)
                    wait_text(first, "CLI_NATIVE_OK")
                    assert cli("rex", "attach", "session:missing", check=False).returncode != 0
                    assert json.loads(cli("rex", "status").stdout)["active"]
                    waited = cli("run", "printf 'WAIT_%s\\n' OK; exit 7", "--wait", check=False)
                    assert waited.returncode == 7 and "WAIT_OK" in waited.stdout, (waited.returncode, waited.stdout, waited.stderr)
                    cli("popup", "printf 'REMOTE_POPUP\\n'; sleep 2", "--width", "60", "--height", "50")
                    view = rpc("session.view", {"session_id": session_id})
                    assert any(layer["kind"] != "tiled" for window in view["windows"] for layer in window["layers"]), view
                    time.sleep(2.5)
                    image_path = Path(tmp) / "test upload.png"
                    image_path.write_bytes(bytes(range(256)) * 300)
                    cli("send-keys", "cat > /dev/null{Enter}", "-p", str(first))
                    cli("send-image", str(image_path), "-p", str(first))
                    cli("send-keys", "{C-c}", "-p", str(first))
                    cli("rex", "detach")
                    assert rpc("session.view", {"session_id": session_id})["windows"]
                    assert cli("rex", "connect", "unix://" + tmp + "/missing.sock", check=False).returncode != 0
                    status = json.loads(cli("rex", "status").stdout)
                    assert not status["connected"] and status["err"], status
                    print("Rex CLI / raw IPC / MCP end-to-end checks passed")
                except BaseException:
                    log.flush()
                    log.seek(0)
                    sys.stderr.write(log.read()[-12000:])
                    raise
                finally:
                    app.terminate()
                    try:
                        app.wait(timeout=20)
                    except subprocess.TimeoutExpired:
                        app.kill()
                        app.wait()
                    run([attyx, "kill-daemon"], env, check=False)
    finally:
        rpc("session.destroy", {"session_id": session_id})


if __name__ == "__main__":
    main()

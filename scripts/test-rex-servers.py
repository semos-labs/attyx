#!/usr/bin/env python3
"""Real two-server switching, restart restoration, and forgetting without data loss."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def main():
    attyx, rex = map(lambda s: str(Path(s).resolve()), sys.argv[1:3])
    with tempfile.TemporaryDirectory(prefix="attyx-rex-servers-", dir="/tmp") as directory:
        root = Path(directory)
        env = os.environ | {"XDG_STATE_HOME": directory, "ATTYX_STATE_SUFFIX": "-servers-test"}
        env.pop("ATTYX_PID", None)
        config = root / "config.toml"
        config.write_text("[sessions]\nenabled=true\n[mcp]\nenabled=false\n")
        (root / "init.lua").write_text("")
        servers = []
        endpoints = []
        app = None
        log = (root / "app.log").open("w+")

        def cli(*args, check=True):
            result = subprocess.run([attyx, "--target", str(app.pid), "rex", *args], env=env,
                                    text=True, capture_output=True, timeout=25)
            if check:
                assert result.returncode == 0, (args, result.stderr)
                return json.loads(result.stdout)
            return result.returncode

        def launch():
            nonlocal app
            app = subprocess.Popen([attyx, "--headless", "--config", str(config)], env=env,
                                   stdout=log, stderr=log, start_new_session=True)
            for _ in range(150):
                assert app.poll() is None, "app exited"
                if cli("status", check=False) == 0:
                    return
                time.sleep(.05)
            raise AssertionError("app startup timeout")

        try:
            for index in range(2):
                endpoint = "unix://" + str(root / f"server{index}.sock")
                endpoints.append(endpoint)
                servers.append(subprocess.Popen([rex, "server", "run", "--listen", endpoint,
                    "--state-dir", str(root / f"state{index}"), "--config", str(root / "init.lua"),
                    "--restore=false"], stdout=log, stderr=log))
            for _ in range(100):
                if all(Path(e[7:]).exists() for e in endpoints): break
                time.sleep(.05)
            launch()
            ids = []
            for index, endpoint in enumerate(endpoints):
                assert cli("connect", endpoint)["connected"]
                ids.append(cli("create", f"server-{index}")["session_id"])
                assert cli("attach", ids[-1])["attached"]
            assert len(cli("servers")) == 2
            selected_before = cli("status")["session_id"]
            for endpoint, name in zip(endpoints, ["Build", "Staging"]):
                assert cli("server-rename", endpoint, name)["renamed"]
            assert cli("status")["session_id"] == selected_before
            assert [s["name"] for s in cli("servers")] == ["Build", "Staging"]
            assert [s["endpoint"] for s in cli("servers")] == [e[7:] for e in endpoints]
            for name in ["", "   ", "x" * 64, "bad\nname"]:
                assert cli("server-rename", endpoints[0], name, check=False) != 0
            assert cli("server-rename", "unix:///unknown-server.sock", "Missing", check=False) != 0
            # A failed atomic save must retain the previous in-memory name.
            settings_file = next(root.rglob("rex-servers-test.json"))
            settings_bytes = settings_file.read_bytes()
            settings_file.unlink()
            settings_file.mkdir()
            try:
                assert cli("server-rename", endpoints[0], "Not saved", check=False) != 0
                assert cli("servers")[0]["name"] == "Build"
            finally:
                settings_file.rmdir()
                settings_file.write_bytes(settings_bytes)
            cli("connect", endpoints[0])
            cli("attach", ids[0])
            app.terminate()
            app.wait(timeout=20)
            launch()
            for _ in range(200):
                status = cli("status")
                if status["active"] and not status["loading"]: break
                time.sleep(.05)
            assert status["session_id"] == ids[0] and status["active"], status
            assert len(cli("servers")) == 2
            assert [s["name"] for s in cli("servers")] == ["Build", "Staging"]
            cli("detach")
            settings = list(root.rglob("rex-servers-test.json"))
            assert len(settings) == 1
            assert json.loads(settings[0].read_text())["active"] is None
            app.terminate()
            app.wait(timeout=20)
            launch()
            time.sleep(.3)
            assert not cli("status")["active"]
            cli("connect", endpoints[0])
            cli("attach", ids[0])
            cli("forget", endpoints[0])
            assert len(cli("servers")) == 1
            reply = subprocess.run([rex, "--autostart=false", "--server", endpoints[0],
                "api", "call", "session.view", json.dumps({"session_id": ids[0]})], capture_output=True, text=True)
            assert reply.returncode == 0, reply.stderr
            app.terminate()
            app.wait(timeout=20)
            launch()
            assert len(cli("servers")) == 1
            assert cli("servers")[0]["name"] == "Staging"
            print("Rex server naming / failed-save rollback / switching / restart restore / forget checks passed")
        except BaseException:
            log.flush(); log.seek(0)
            sys.stderr.write(log.read()[-6000:])
            raise
        finally:
            if app is not None and app.poll() is None:
                app.terminate(); app.wait(timeout=20)
            subprocess.run([attyx, "kill-daemon"], env=env, capture_output=True, timeout=20)
            for server in servers:
                server.terminate(); server.wait(timeout=20)
            log.close()


if __name__ == "__main__":
    main()

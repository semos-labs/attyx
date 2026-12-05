#!/usr/bin/env python3
"""Fetch a checksum-pinned, standalone Rex binary for conformance tests only."""
import hashlib
import io
import os
from pathlib import Path
import platform
import sys
import urllib.request
import zipfile

COMMIT = "12ce71760c4761c2025b5007fee631df9ff88044"
SHA256 = {
    ("darwin", "arm64"): "873c8e85a6132700fa608e282a32994b78891016b5cca7bf69480af6a79b89a6",
    ("darwin", "amd64"): "6409d8afff466779424399700feeaaa044c808089e18f5b007a95282cb0e7f93",
    ("linux", "arm64"): "a30c0df406dc5b58bd168dff8b8654cd42ea68e80e18f2e8504cb63ac9b8b904",
    ("linux", "amd64"): "fa5227c09c7fb7e169b24809390b1b734ec590bcaaa362370dea5cb85f08beb5",
}

def main():
    system = platform.system().lower()
    arch = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "amd64"}[platform.machine()]
    expected = SHA256[system, arch]
    url = f"https://blob.superlogical.com/download/rex/snapshot/{COMMIT}/rex-{system}-{arch}.zip"
    with urllib.request.urlopen(url, timeout=60) as response:
        archive = response.read(64 * 1024 * 1024)
    if hashlib.sha256(archive).hexdigest() != expected:
        raise RuntimeError("Rex test archive checksum mismatch")
    destination = Path(sys.argv[1]).resolve()
    destination.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(archive)) as zipped:
        matches = [entry for entry in zipped.infolist() if Path(entry.filename).name == "rex" and not entry.is_dir()]
        if len(matches) != 1 or matches[0].file_size > 128 * 1024 * 1024:
            raise RuntimeError("Unexpected Rex archive contents")
        binary = destination / "rex"
        binary.write_bytes(zipped.read(matches[0]))
        os.chmod(binary, 0o755)
    print(binary)

if __name__ == "__main__":
    main()

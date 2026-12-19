"""Exercise the signed executable with an empty, offline host before archiving it."""
from __future__ import annotations

import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time

from plugin_quality import ROOT, read_json


# Only an empty installation. Never grant a prompt, read a credential or run a command.
HOST_REPLIES = {
    "host.legacyProviders.export": {"providers": []},
    "host.storage.get": {"exists": False}, "host.storage.set": {"ok": True},
    "host.storage.delete": {"ok": True}, "host.secrets.get": {"exists": False},
    "host.secrets.list": {"keys": []}, "host.schedule.list": {"items": []},
    "host.schedule.set": {"ok": True}, "host.schedule.cancel": {"ok": True},
    "host.permissions.status": {"permissions": []},
    "host.wifi.status": {"authorizationStatus": "denied", "powerOn": False, "savedSSIDs": []},
}


def verify_reply(method: str, message: dict, manifest: dict, protocol_version: int) -> None:
    if method == "page.action":
        error = message.get("error")
        if "result" in message or not isinstance(error, dict) or error.get("code") != -32602:
            raise ValueError("unsupported page.action returned success or the wrong error")
        if "audit.unsupported" in json.dumps(error):
            raise ValueError("invalid action echoed the input")
        return
    result = message.get("result")
    if "error" in message or not isinstance(result, dict):
        raise ValueError(f"{method} did not return a result")
    if method == "plugin.handshake":
        if (result.get("pluginID"), result.get("pluginVersion"), result.get("protocolVersion")) != (
                manifest["id"], manifest["version"], protocol_version):
            raise ValueError("signed executable disagrees with manifest")
    elif not isinstance(result.get("blocks"), list) or not result["blocks"]:
        raise ValueError(f"{method} returned an empty document")


def exercise(child, manifest: dict, handshake: dict, limit: int) -> None:
    def send(**data):
        child.stdin.write(json.dumps({"jsonrpc": "2.0", **data}).encode() + b"\n")
        child.stdin.flush()

    buffer = b""
    deadline = time.monotonic() + 30
    with selectors.DefaultSelector() as ready:
        ready.register(child.stdout, selectors.EVENT_READ)
        for index, (method, params) in enumerate((
            ("plugin.handshake", handshake), ("page.render", {}),
            ("page.action", {"actionId": "audit.unsupported"}), ("page.action", {}),
            ("popover.render", {}),
        )):
            request = f"review-{index}"
            send(id=request, method=method, params=params)
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ValueError(f"{method} exceeded the offline test deadline")
                if b"\n" not in buffer:
                    if not ready.select(remaining):
                        continue
                    chunk = os.read(child.stdout.fileno(), 65536)
                    if not chunk:
                        raise ValueError(f"executable closed before {method} reply")
                    buffer += chunk
                    if b"\n" not in buffer:
                        if len(buffer) > limit:
                            raise ValueError("oversized RPC message")
                        continue
                line, buffer = buffer.split(b"\n", 1)
                if len(line) > limit:
                    raise ValueError("oversized RPC message")
                reply = json.loads(line)
                if "method" in reply:
                    if "id" in reply:
                        if reply["method"] not in HOST_REPLIES:
                            raise ValueError("unexpected host RPC on an empty installation")
                        send(id=reply["id"], result=HOST_REPLIES[reply["method"]])
                    continue
                if reply.get("id") != request or reply.get("jsonrpc") != "2.0":
                    raise ValueError(f"{method} returned a malformed response ID or RPC version")
                verify_reply(method, reply, manifest, handshake["protocolVersion"])
                break
        send(method="plugin.shutdown", params={})
        child.stdin.close()
        if child.wait(timeout=8) != 0:
            raise ValueError("executable did not shut down cleanly")


def run(stage: Path) -> None:
    manifest = read_json(stage / "manifest.json")
    contract = read_json(ROOT / "contracts/host-contract.json")
    protocol = contract["pluginProtocol"]
    exe = stage / manifest["runtime"]["entry"]
    if not exe.is_file() or exe.resolve() != exe or exe.parent != stage / "bin":
        raise ValueError("unexpected executable path")
    with tempfile.TemporaryDirectory(prefix="rpc-", dir=stage) as folder:
        work = Path(folder).resolve()
        home = work / "home"
        data = work / "data"
        home.mkdir()
        data.mkdir()
        handshake = {
            "hostVersion": contract["hostVersion"], "protocolVersion": protocol["version"],
            "locale": "zh-Hans", "hostCapabilities": protocol["hostCapabilities"],
            "dataDirectory": str(data), "options": {},
        }
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(home), "CFFIXED_USER_HOME": str(home),
               "TMPDIR": str(work) + "/", "AIBRO_PLUGIN_ID": manifest["id"],
               "AIBRO_PLUGIN_DATA_DIR": str(data), "AIBRO_HOST_VERSION": contract["hostVersion"]}
        job, binary, user = (json.dumps(str(p), ensure_ascii=False) for p in (work, exe, Path.home().resolve()))
        profile = work / "offline.sb"
        profile.write_text(f"""(version 1)
(allow default)
(deny network* appleevent-send)
(deny process-exec (require-not (literal {binary})))
(deny file-read-data (require-all (subpath {user}) (require-not (subpath {job})) (require-not (literal {binary}))))
(deny file-write* (require-not (subpath {job})))
""")
        with subprocess.Popen(["/usr/bin/sandbox-exec", "-f", str(profile), str(exe)],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              env=env, cwd=data) as child:
            try:
                exercise(child, manifest, handshake, protocol["maximumFrameBytes"])
            finally:
                if child.poll() is None:
                    child.kill()
        print(f"offline RPC verified: {manifest['id']} {manifest['version']}")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve())

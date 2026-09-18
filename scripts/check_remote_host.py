#!/usr/bin/env python3
"""Qualify authenticated loopback host adapters: two receiver and five sender VMs."""
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/remote_host"


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=10)


def main():
    subprocess.run(["mix", "deps.get"], cwd=HOST, check=True, timeout=60)
    subprocess.run(["mix", "compile", "--warnings-as-errors"], cwd=HOST, check=True, timeout=60)
    with tempfile.TemporaryDirectory(prefix="loom-remote-host-") as directory:
        scratch = Path(directory)
        key = scratch / "secret"
        key.write_bytes(os.urandom(32))
        key.chmod(0o600)
        endpoint = scratch / "endpoint.json"
        evidence = scratch / "evidence.json"

        def command(mode, store):
            return ["mix", "run", "--no-start", "scripts/qualify.exs", mode,
                    str(scratch / store), str(key), str(endpoint), str(evidence)]

        def sender(mode):
            subprocess.run(command(mode, "sender"), cwd=HOST, check=True, timeout=45)

        first_id = None
        for boot, modes in [("receiver-drop", ["queue", "deliver", "cancel"]),
                            ("receiver", ["recover", "verify"])]:
            endpoint.unlink(missing_ok=True)
            log_path = scratch / f"{boot}.log"
            with log_path.open("w") as log:
                receiver = subprocess.Popen(command(boot, "receiver"), cwd=HOST,
                                            stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
                try:
                    deadline = time.monotonic() + 30
                    while not endpoint.exists():
                        if receiver.poll() is not None or time.monotonic() >= deadline:
                            raise RuntimeError("receiver failed to start: " + log_path.read_text())
                        time.sleep(0.05)
                    # The file is published only after the durable identity commits.
                    info = json.loads(endpoint.read_text())
                    if first_id is None:
                        first_id = info["receiver_id"]
                    else:
                        assert info["receiver_id"] == first_id, "receiver identity changed on restart"
                    for mode in modes:
                        sender(mode)
                finally:
                    stop(receiver)
    print("Authenticated remote host qualification passed: five sender boots, two receiver boots; no providers")


if __name__ == "__main__":
    main()

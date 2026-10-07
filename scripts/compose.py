#!/usr/bin/env python3
"""Start and stop the repository-owned local Loom Compose stack. No other repo is used."""
import argparse
import os
from pathlib import Path
import secrets
import subprocess

ROOT = Path(__file__).resolve().parents[1]
STATE = ROOT / ".local/compose"


def run(args):
    subprocess.run(args, cwd=ROOT, check=True)


def certificates():
    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=STATE, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
            "-subj", "/CN=Loom local CA", "-keyout", "postgres-ca.key", "-out", "postgres-ca.crt",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=postgres",
            "-keyout", "postgres.key", "-out", "postgres.csr")
    extension = STATE / "postgres.ext"
    extension.write_text("subjectAltName=DNS:postgres\nbasicConstraints=critical,CA:FALSE\n"
                         "keyUsage=critical,digitalSignature,keyEncipherment\n"
                         "extendedKeyUsage=serverAuth\n")
    openssl("x509", "-req", "-in", "postgres.csr", "-CA", "postgres-ca.crt",
            "-CAkey", "postgres-ca.key", "-CAcreateserial", "-days", "365",
            "-extfile", "postgres.ext", "-out", "postgres.crt")
    for name in ("postgres.key", "postgres-ca.key"):
        os.chmod(STATE / name, 0o600)
    for name in ("postgres.csr", "postgres.ext", "postgres-ca.srl"):
        (STATE / name).unlink()


def initialize():
    marker = STATE / "compose.env"
    if marker.exists():
        for name in ("admin.password", "runtime.password", "receipt.key", "session.key",
                     "app.token", "worker.token", "postgres-ca.crt", "postgres.crt", "postgres.key"):
            if not (STATE / name).is_file():
                raise RuntimeError(f"Missing {name}; restore the existing credentials, do not regenerate them")
        (STATE / "authoring").mkdir(exist_ok=True, mode=0o700)
        return
    if STATE.exists() and any(STATE.iterdir()):
        raise RuntimeError("Incomplete initialization; inspect .local/compose before retrying")
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    (STATE / "authoring").mkdir(exist_ok=True, mode=0o700)
    os.chmod(STATE, 0o700)
    for name in ("admin.password", "runtime.password", "receipt.key", "session.key", "app.token", "worker.token"):
        with (STATE / name).open("x") as stream:
            os.chmod(stream.fileno(), 0o600)
            stream.write(secrets.token_hex(64 if name == "session.key" else 32) + "\n")
    certificates()
    (STATE / "worker").mkdir(mode=0o700)
    marker.write_text(f"LOOM_UID={os.getuid()}\nLOOM_GID={os.getgid()}\n"
                      f"LOOM_DASHBOARD_PORT={os.environ.get('LOOM_DASHBOARD_PORT', '4116')}\n"
                      f"LOOM_API_PORT={os.environ.get('LOOM_API_PORT', '4117')}\n")
    os.chmod(marker, 0o600)


def compose(*args):
    return ["docker", "compose", "--env-file", str(STATE / "compose.env"),
            "-f", str(ROOT / "compose.yaml"), *args]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["init", "build", "migrate", "up", "down", "status", "logs"])
    action = parser.parse_args().action
    if action in {"init", "up", "build"}:
        initialize()
    if action == "init":
        print("Local credentials initialized in .local/compose (not versioned).")
    elif action == "build":
        run(compose("build", "loom", "worker"))
    elif action == "migrate":
        run(compose("run", "--rm", "migrate"))
    elif action == "up":
        run(compose("build", "loom", "worker"))
        # Explicit administrative job, separate from normal application startup.
        run(compose("run", "--rm", "migrate"))
        run(compose("up", "-d", "--wait", "--wait-timeout", "90", "loom", "worker"))
    elif action == "down":
        run(compose("down"))  # Never delete volumes or credentials.
    elif action == "status":
        run(compose("ps"))
    else:
        run(compose("logs", "--tail", "100", "loom", "worker", "postgres"))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Start and stop the repository-owned local Loom Compose stack. No other repo is used."""
import argparse
import getpass
import os
from pathlib import Path
import re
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


def secret(path, value):
    with path.open("x") as stream:
        os.chmod(stream.fileno(), 0o600)
        stream.write(value + "\n")


def workspace():
    """What was added since the first version; an older stack gets it as well."""
    for name in ("access", "workflows"):
        (STATE / name).mkdir(exist_ok=True, mode=0o700)
    (STATE / "operations.env").touch(mode=0o600)
    if not (STATE / "operator.token").exists():
        secret(STATE / "operator.token", secrets.token_hex(32))
    if not (STATE / "access/users").exists():
        secret(STATE / "access/users", f"# name role token\n{person()} operator {secrets.token_hex(32)}")
    # The samples, until the folder has workflows of its own, and what an older stack
    # kept in its folder `authoring`.
    if not any((STATE / "workflows").glob("*.json")):
        for folder in (ROOT / "examples/workflows", STATE / "authoring"):
            for file in sorted(folder.glob("*.json")):
                (STATE / "workflows" / file.name).write_bytes(file.read_bytes())


def person():
    """The name whoever starts the stack gets in its dashboard."""
    try:
        name = getpass.getuser()
    except (KeyError, OSError):
        name = ""
    valid = re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._@+-]{0,127}", name)
    return name if valid and name not in {"app", "worker", "operator", "folder", "loom"} else "me"


def welcome():
    config = dict(line.split("=", 1) for line in (STATE / "compose.env").read_text().splitlines() if "=" in line)
    users = [line.split() for line in (STATE / "access/users").read_text().splitlines()]
    users = [user for user in users if len(user) == 3 and not user[0].startswith("#")]
    print(f"\nLoom is at http://localhost:{config.get('LOOM_API_PORT', '4117')}")
    if users:
        print(f"Sign in as {users[0][0]} with this token: {users[0][2]}")
    print(f"People and their tokens: {STATE / 'access/users'}")
    print(f"Workflows: {config.get('LOOM_WORKFLOWS', STATE / 'workflows')}")


def use_workflows(folder):
    """Serve `folder` from now on: compose.env keeps it."""
    folder = folder.resolve()
    if not folder.is_dir():
        raise SystemExit(f"No workflows folder at {folder}")
    marker = STATE / "compose.env"
    lines = [line for line in marker.read_text().splitlines() if not line.startswith("LOOM_WORKFLOWS=")]
    marker.write_text("\n".join([*lines, f"LOOM_WORKFLOWS={folder}"]) + "\n")


def initialize():
    marker = STATE / "compose.env"
    if marker.exists():
        for name in ("admin.password", "runtime.password", "app.token", "worker.token", "postgres-ca.crt", "postgres.crt", "postgres.key"):
            if not (STATE / name).is_file():
                raise RuntimeError(f"Missing {name}; restore the existing credentials, do not regenerate them")
        workspace()
        return
    if STATE.exists() and any(STATE.iterdir()):
        raise RuntimeError("Incomplete initialization; inspect .local/compose before retrying")
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(STATE, 0o700)
    for name in ("admin.password", "runtime.password", "app.token", "worker.token"):
        secret(STATE / name, secrets.token_hex(32))
    workspace()
    certificates()
    (STATE / "worker").mkdir(mode=0o700)
    marker.write_text(f"LOOM_UID={os.getuid()}\nLOOM_GID={os.getgid()}\n"
                      f"LOOM_API_PORT={os.environ.get('LOOM_API_PORT', '4117')}\n")
    os.chmod(marker, 0o600)


def compose(*args):
    return ["docker", "compose", "--env-file", str(STATE / "compose.env"),
            "-f", str(ROOT / "compose.yaml"), *args]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["init", "build", "migrate", "up", "down", "status", "logs"])
    parser.add_argument("--workflows", type=Path, metavar="DIR",
                        help="With init or up: serve this folder of workflows (kept for later starts)")
    args = parser.parse_args()
    action = args.action
    if args.workflows and action not in {"init", "up"}:
        parser.error("--workflows goes with init or up")
    if action in {"init", "up", "build"}:
        initialize()
    if args.workflows:
        use_workflows(args.workflows)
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
        welcome()
    elif action == "down":
        run(compose("down"))  # Never delete volumes or credentials.
    elif action == "status":
        run(compose("ps"))
    else:
        run(compose("logs", "--tail", "100", "loom", "worker", "postgres"))


if __name__ == "__main__":
    main()

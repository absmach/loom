# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Run one worker until its handler kills the process (used by the kill demo)."""

import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))
sys.path.insert(0, os.path.dirname(__file__))

from agent_handlers import HANDLERS  # noqa: E402
from loom_worker import Client, Worker  # noqa: E402

worker = Worker(Client(os.environ["LOOM_URL"], "worker"), HANDLERS, name="doomed")
deadline = time.time() + 30
while time.time() < deadline:
    worker.run_once()
    time.sleep(0.1)
sys.exit(1)  # the handler should have exited the process before this

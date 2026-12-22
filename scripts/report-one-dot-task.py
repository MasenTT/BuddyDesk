#!/usr/bin/env python3
"""Report one explicitly selected local Dot task stage; no discovery or retries."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--task-id", required=True, type=uuid.UUID,
                    help="one random local task UUID; reuse only for this task")
parser.add_argument("--scope", required=True,
                    help="stable random 64-character hex alias for this local pairing")
parser.add_argument("--revision", required=True, type=int)
parser.add_argument("--state", required=True,
                    choices=("planning", "running", "waiting", "completed", "failed", "stopped"))
args = parser.parse_args()
if not re.fullmatch("[0-9a-f]{64}", args.scope) or not 0 < args.revision < 2**63:
    parser.error("invalid local scope or revision")
now = time.time_ns() // 1_000_000
payload = dict(version=2, source="Dot", accountScope=args.scope, eventId=str(uuid.uuid4()),
               taskId=str(args.task_id), revision=args.revision, state=args.state,
               occurredAtMs=now, sentAtMs=now)
with tempfile.TemporaryDirectory(prefix="agentdesk-one-dot-") as root:
    file = Path(root) / "event.json"
    with os.fdopen(os.open(file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as out:
        json.dump(payload, out)
    publisher = Path(__file__).with_name("report-dot-task.py")
    try:
        result = subprocess.run([sys.executable, str(publisher), "--metadata", str(file)],
                                timeout=2, check=False)
    except (OSError, subprocess.TimeoutExpired):
        sys.exit("LOCAL_DOT_EVENT_NOT_SENT")
sys.exit(result.returncode)

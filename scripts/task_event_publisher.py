#!/usr/bin/env python3
"""Send one explicitly authorized task state change to the same Mac's AgentDesk.

No login, transcript parsing, scan, heartbeat, retry, or network listener.
Use an owned 0600 file containing the event (never pass a secret on the CLI).
"""
import argparse
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import time
import uuid

BUDGET = 0.5
IO_BUDGET = 0.4
PROVIDERS = {"Dot":("dot","dot-task-events-v2"),"ChatGPT Work":("chatgpt-work","chatgpt-work-events-v2")}
FIELDS = {"version", "source", "accountScope", "eventId", "taskId", "revision", "state", "occurredAtMs", "sentAtMs"}
STATES = {"running", "waiting", "planning", "completed", "failed", "stopped"}


def private_file(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        meta = os.fstat(stream.fileno())
        if (meta.st_uid != os.geteuid() or not stat.S_ISREG(meta.st_mode)
                or meta.st_nlink != 1 or meta.st_mode & 0o077 or not 0 < meta.st_size <= limit):
            raise ValueError
        data = stream.read(limit + 1)
        if len(data) != meta.st_size:
            raise ValueError
        return data


def parse_unique(raw):
    def fields(items):
        values = dict(items)
        if len(values) != len(items):
            raise ValueError
        return values
    return json.loads(raw, object_pairs_hook=fields)


def event_payload(path, now_ms, source):
    payload = private_file(path, 2048)
    event = parse_unique(payload)
    if (type(event) is not dict or set(event) not in (FIELDS, FIELDS | {"title"})
            or event["version"] != 2 or event["source"] != source
            or type(event["revision"]) is not int or not 0 < event["revision"] < 2**63
            or event["state"] not in STATES
            or type(event["sentAtMs"]) is not int or type(event["occurredAtMs"]) is not int
            or not now_ms - 20000 <= event["occurredAtMs"] <= event["sentAtMs"] <= now_ms + 1000
            or not re.fullmatch(r"[0-9a-f]{64}", event["accountScope"])):
        raise ValueError
    if "title" in event and (type(event["title"]) is not str or len(event["title"].encode()) > 256):
        raise ValueError
    for name in ("taskId", "eventId"):
        if str(uuid.UUID(event[name])) != event[name].lower():
            raise ValueError
    return payload


def attempt(event_file,source):
    stem,capability=PROVIDERS[source]
    deadline = time.monotonic() + IO_BUDGET
    folder = Path.home() / "Library/Application Support/BuddyDesk/Bridge"
    root = folder.lstat()
    if root.st_uid != os.geteuid() or not stat.S_ISDIR(root.st_mode) or root.st_mode & 0o077:
        raise ValueError
    endpoint = folder / (stem+".sock")
    owner = endpoint.lstat()
    if owner.st_uid != os.geteuid() or not stat.S_ISSOCK(owner.st_mode) or owner.st_mode & 0o077:
        raise ValueError
    data = parse_unique(private_file(folder / (stem+".json"), 4096))
    if (type(data) is not dict or set(data) != {"version", "source", "endpoint", "keyBase64", "capability"}
            or data["version"] != 1 or data["source"] != source or data["capability"] != capability):
        raise ValueError
    declared = Path(data["endpoint"])
    # Resolves the macOS /tmp vs /private/tmp spelling without broadening the
    # credential's scope: exact canonical socket and identical dev + inode.
    if declared.resolve(strict=True) != endpoint.resolve(strict=True):
        raise ValueError
    actual = declared.lstat()
    if not stat.S_ISSOCK(actual.st_mode) or (actual.st_dev, actual.st_ino) != (owner.st_dev, owner.st_ino):
        raise ValueError
    key = base64.b64decode(data["keyBase64"], validate=True)
    if len(key) != 32:
        raise ValueError
    payload = event_payload(event_file, int(time.time() * 1000),source)
    frame = b"BUDDYDESK/1 " + hmac.digest(key, payload, hashlib.sha256).hex().encode("ascii") + b"\n" + payload
    def arm(sock):
        remaining = deadline-time.monotonic()
        if remaining <= 0:
            raise TimeoutError
        sock.settimeout(remaining)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        arm(connection);connection.connect(str(endpoint))
        if hasattr(connection, "getpeereid") and connection.getpeereid()[0] != os.geteuid():
            raise ValueError
        arm(connection);connection.sendall(frame)
        connection.shutdown(socket.SHUT_WR)
        result = b""
        while b"\n" not in result and len(result) < 16:
            arm(connection);part=connection.recv(16-len(result))
            if not part:
                break
            result += part
        return result == b"ok\n"


def main(source):
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--metadata",required=True,type=Path,
                     help="already-authorized one-event JSON file, mode 0600")
    mode=cli.add_mutually_exclusive_group()
    mode.add_argument("--background",action="store_true",
                      help="return after dispatch; status is best effort; this does not acknowledge delivery")
    mode.add_argument("--worker",action="store_true",help=argparse.SUPPRESS)
    opt=cli.parse_args()
    if opt.worker:
        try:
            ok=attempt(opt.metadata,source)
        except (OSError,ValueError,TypeError,KeyError,AttributeError,UnicodeError,OverflowError):
            ok=False
        if ok:
            print("LOCAL_DOT_EVENT_ACCEPTED" if source=="Dot" else "LOCAL_CHATGPT_WORK_EVENT_ACCEPTED")
            return 0
        print("LOCAL_DOT_EVENT_NOT_SENT",file=sys.stderr)
        return 1

    base=[sys.executable,str(Path(sys.argv[0]).resolve()),"--metadata",str(opt.metadata.absolute())]
    try:
        if opt.background:
            subprocess.Popen(base,start_new_session=True,stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,close_fds=True)
            return 0
        result=subprocess.run(base+["--worker"],timeout=BUDGET)
        return result.returncode
    except (OSError,subprocess.TimeoutExpired):
        print("LOCAL_DOT_EVENT_NOT_SENT",file=sys.stderr)
        return 1

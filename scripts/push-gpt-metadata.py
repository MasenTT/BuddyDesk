#!/usr/bin/env python3
"""Forward one already-authorized metadata event to AgentDesk on this Mac.

This tool has no network, OpenAI login, cookie, message-reading, or auto-refresh logic.
The input event's account scope, sequence, and timestamp belong to its producer.
"""
import argparse
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import socket
import stat
import sys

MAX_PAYLOAD = 512 * 1024
EVENT_KEYS = {"version", "source", "syncedAtMs", "sessions", "accountScope", "sequence"}
CONF_KEYS = {"version", "source", "endpoint", "keyBase64"}


def read_private(path: Path, limit: int) -> bytes:
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    fd = os.open(path, flags)
    try:
        meta = os.fstat(fd)
        if (
            meta.st_uid != os.geteuid() or not stat.S_ISREG(meta.st_mode)
            or meta.st_nlink != 1 or meta.st_mode & 0o077 or not 0 < meta.st_size <= limit
        ):
            raise ValueError
        with os.fdopen(os.dup(fd), "rb") as stream:
            output = stream.read(limit + 1)
        if len(output) != meta.st_size:
            raise ValueError
        return output
    finally:
        os.close(fd)


def main() -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--source", required=True, choices=("ChatGPT", "Dot"))
    cli.add_argument("--metadata", required=True, type=Path, help="already-authorized event JSON, mode 0600")
    opt = cli.parse_args()
    folder = Path.home() / "Library/Application Support/BuddyDesk/Bridge"
    name = opt.source.lower()
    endpoint = folder / (name + ".sock")
    try:
        info = folder.lstat()
        if info.st_uid != os.geteuid() or not stat.S_ISDIR(info.st_mode) or info.st_mode & 0o077:
            raise ValueError
        info = endpoint.lstat()
        if info.st_uid != os.geteuid() or not stat.S_ISSOCK(info.st_mode) or info.st_mode & 0o077:
            raise ValueError
        pairing = json.loads(read_private(folder / (name + ".json"), 4096))
        if (
            type(pairing) is not dict or set(pairing) != CONF_KEYS or pairing["version"] != 1
            or pairing["source"] != opt.source or pairing["endpoint"] != str(endpoint)
        ):
            raise ValueError
        key = base64.b64decode(pairing["keyBase64"], validate=True)
        if len(key) != 32:
            raise ValueError

        payload = read_private(opt.metadata, MAX_PAYLOAD)
        event = json.loads(payload)
        if type(event) is not dict or set(event) != EVENT_KEYS or event["source"] != opt.source:
            raise ValueError
        mac = hmac.digest(key, payload, hashlib.sha256).hex()
        frame = f"BUDDYDESK/1 {mac}\n".encode("ascii") + payload
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(2.5)
            connection.connect(str(endpoint))
            if hasattr(connection, "getpeereid") and connection.getpeereid()[0] != os.geteuid():
                raise ValueError
            connection.sendall(frame)
            connection.shutdown(socket.SHUT_WR)
            result = connection.makefile("rb").readline(32)
        if result == b"ok\n":
            print("AgentDesk accepted one local metadata event.")
            return 0
        print("AgentDesk rejected the event. Check scope, sequence, evidence, and timestamp.", file=sys.stderr)
        return 1
    except (OSError, ValueError, TypeError, KeyError, UnicodeError):
        print("No usable local pairing or authorized metadata file for that source.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

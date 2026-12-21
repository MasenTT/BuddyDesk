"""Execute the public Dot sender against offline, stalled and accepting local Unix sockets."""
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

provider = sys.argv[1] if len(sys.argv)>1 else "Dot"
assert provider in ("Dot","ChatGPT Work")
stem = "dot" if provider=="Dot" else "chatgpt-work"
prog = str(Path(__file__).resolve().parents[1] / f"scripts/report-{stem}-task.py")
assert Path(prog).is_file(), "Dot task sender is not installed"

with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="ad-pub.") as tmp:
    home = Path(tmp)
    folder = home / "Library/Application Support/BuddyDesk/Bridge"
    folder.mkdir(mode=0o700, parents=True)
    event = home / "event.json"
    endpoint = folder / (stem+".sock")
    scope = "ab" * 32
    def make_event(**extra):
        now = int(time.time() * 1000)
        item = dict(version=2, source=provider, accountScope=scope,
                    eventId="22222222-2222-4222-8222-222222222222",
                    taskId="33333333-3333-4333-8333-333333333333",
                    revision=1, state="running", occurredAtMs=now, sentAtMs=now)
        item.update(extra)
        event.write_text(json.dumps(item), encoding="utf-8")
        event.chmod(0o600)
    make_event()
    command = [sys.executable, prog, "--metadata", str(event)]
    env = {**os.environ, "HOME":str(home), "CFFIXED_USER_HOME":str(home), "PYTHONNOUSERSITE":"1"}
    def send(*extra):
        start=time.monotonic()
        reply=subprocess.run(command+list(extra),env=env,capture_output=True,timeout=1.5)
        return reply,time.monotonic()-start
    reply, sec=send()
    assert reply.returncode != 0 and sec<0.65
    print(f"PASS: Offline publisher returns once ({sec*1000:.0f} ms)")
    key=os.urandom(32)
    descriptor=folder/(stem+".json")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
        server.bind(str(endpoint));endpoint.chmod(0o600);server.listen(2);server.settimeout(1.5)
        # Resolve the accepted spelling only after it is proven to name this same Unix socket.
        bind_name=Path(str(endpoint).removeprefix("/private"))
        assert bind_name.samefile(endpoint)
        descriptor.write_text(json.dumps(dict(version=1, source=provider, endpoint=str(bind_name),
                                               capability=stem+"-events-v2" if provider=="ChatGPT Work" else "dot-task-events-v2", keyBase64=base64.b64encode(key).decode())),
                              encoding="utf-8")
        descriptor.chmod(0o600)
        reply, sec=send()
        assert reply.returncode != 0 and sec<0.66,sec
        first,_=server.accept()
        with first:
            first.settimeout(1)
            data=first.recv(4096)
            assert data.startswith(b"BUDDYDESK/1 ")
        server.settimeout(0.08)
        try:
            second,_=server.accept();second.close()
            raise AssertionError("publisher retried a stalled receiver")
        except (TimeoutError, socket.timeout):
            pass
        print(f"PASS: Stalled receiver costs at most one bounded attempt ({sec*1000:.0f} ms incl. process startup); no retries")
        reply, sec=send("--background")
        assert reply.returncode==0 and sec<0.30,sec
        server.settimeout(2)
        with server.accept()[0] as background:
            background.settimeout(1.2)
            while background.recv(4096):
                pass
        print(f"PASS: Background sender returns independently of receiver acknowledgement ({sec*1000:.0f} ms)")
        server.settimeout(0.1)
        make_event(body="synthetic text")
        reply, sec=send()
        assert reply.returncode!=0
        try:
            unexpected,_=server.accept();unexpected.close()
            raise AssertionError("forbidden field was sent to socket")
        except (TimeoutError, socket.timeout):
            pass
        print("PASS: Unknown input fields and conversation body are blocked before sending")
        make_event()
        checked=[]
        def confirm():
            sock,_=server.accept()
            with sock:
                content=bytearray()
                while data:=sock.recv(4096):
                    content.extend(data)
                header,payload=bytes(content).split(b"\n",1)
                checked.append(hmac.compare_digest(header,b"BUDDYDESK/1 "+hmac.digest(key,payload,hashlib.sha256).hex().encode()))
                sock.sendall(b"ok\n")
        server.settimeout(2)
        thread=threading.Thread(target=confirm);thread.start()
        reply,sec=send()
        thread.join(2)
        assert checked==[True] and reply.returncode==0 and sec<0.66,(reply.stderr,sec)
        print(f"PASS: Valid producer payload is signed and succeeds ({sec*1000:.0f} ms)")
print("DOT_PUBLISHER_OK" if provider=="Dot" else "CHATGPT_WORK_PUBLISHER_OK")

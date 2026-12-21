#!/usr/bin/env python3
"""Workload for the outage test: outage.py write DIR ACKLOG EVENTS | outage.py verify DIR ACKLOG

write: until SIGTERM, writes up to RATE files a second whose content follows from their name, fsyncs each file and
its directory, and only then appends the name to ACKLOG. So ACKLOG lists exactly what the filesystem acknowledged as
durable. A failed file is recorded in EVENTS (JSON lines) and retried every second, so the log shows when errors start
and stop.

verify: checks that every name in ACKLOG exists with the right content, and prints a JSON summary. Exit 1 if not.
"""
import hashlib
import json
import os
import signal
import sys
import time

SIZE = 64 * 1024
DIRS = 50
RATE = 50  # files per second at most: steady load, and a 20-minute test stays around 1 GiB


def content(name):
    return hashlib.shake_256(name.encode()).digest(SIZE)


def fsync_path(path, flags):
    fd = os.open(path, flags)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(top, acklog, events):
    stop = False

    def on_term(*_):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, on_term)
    ack = open(acklog, "a", buffering=1)
    ev = open(events, "a", buffering=1)

    def event(kind, **kw):
        ev.write(json.dumps({"t": round(time.time(), 3), "event": kind, **kw}) + "\n")

    for d in range(DIRS):
        os.makedirs(os.path.join(top, f"d{d:02}"), exist_ok=True)
    event("start")
    i, errors, failing_since = 0, 0, None
    due = time.monotonic()
    while not stop:
        # pace, without catching up in a burst after a stall
        due = max(due + 1 / RATE, time.monotonic())
        time.sleep(max(0.0, due - time.monotonic()))
        name = f"d{i % DIRS:02}/f{i:08}"
        path = os.path.join(top, name)
        try:
            data = memoryview(content(name))
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            try:
                while data:
                    data = data[os.write(fd, data):]
                os.fsync(fd)
            finally:
                os.close(fd)
            fsync_path(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY)
        except OSError as e:
            errors += 1
            if failing_since is None:
                failing_since = time.time()
                event("error", file=name, error=f"{e.errno} {e.strerror}")
            time.sleep(1)
            continue
        if failing_since is not None:
            event("recovered", file=name, errors=errors, seconds=round(time.time() - failing_since, 1))
            failing_since = None
        ack.write(name + "\n")
        i += 1
    event("stop", files=i, errors=errors)


def verify(top, acklog):
    with open(acklog) as f:
        names = [line.strip() for line in f if line.strip()]
    result = {"acked": len(names), "ok": 0, "missing": 0, "corrupt": 0, "unreadable": 0, "examples": []}
    for name in names:
        try:
            with open(os.path.join(top, name), "rb") as fh:
                data = fh.read()
        except FileNotFoundError:
            kind = "missing"
        except OSError as e:
            kind = "unreadable"
            name = f"{name} ({e.strerror})"
        else:
            kind = "ok" if data == content(name) else "corrupt"
        result[kind] += 1
        if kind != "ok" and len(result["examples"]) < 10:
            result["examples"].append(f"{kind}: {name}")
    print(json.dumps(result))
    return 0 if result["ok"] == len(names) else 1


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "write":
        write(*sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "verify":
        sys.exit(verify(*sys.argv[2:]))
    else:
        sys.exit(__doc__.splitlines()[0])


if __name__ == "__main__":
    main()

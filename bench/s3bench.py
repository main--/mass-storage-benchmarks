#!/usr/bin/env python3
"""S3 workload and tools for the storage benchmark: s3bench.py CONNECTION COMMAND [ARGS]

CONNECTION: --endpoint URL --region REGION --bucket BUCKET --creds FILE [--prefix PREFIX] [--create-bucket]
FILE holds one `ACCESS_KEY_ID:SECRET` line, as s3backer's --accessFile does.

bench OUT           a blob workload like Stalwart's: PUT, PUT then HEAD (Stalwart's verifyAfterWrite), GET,
                    HEAD, LIST and DELETE at several object sizes and concurrencies, and one large object.
                    Appends one JSON line per phase to OUT.
write ACKLOG EVENTS until SIGTERM, PUTs up to RATE objects a second whose content follows from their key, and appends
                    a key to ACKLOG only once its PUT returned success. A failure goes to EVENTS (JSON lines) and the
                    object is retried every second, as in outage.py.
verify ACKLOG       GETs every acknowledged key and compares; prints a JSON summary, exit 1 if anything is off.
du                  MiB stored under PREFIX (sum of the objects' sizes).
rm                  deletes everything under PREFIX.
probe               what the endpoint does: PUT, ranged GET, conditional PUT (If-None-Match: *), multipart, DELETE.

Needs boto3 (Debian: python3-boto3). Object payloads are random, like encrypted blobs.
"""
import argparse
import concurrent.futures
import hashlib
import io
import json
import os
import random
import signal
import sys
import time

try:
    import boto3
    import boto3.s3.transfer
    import botocore.config
    import botocore.exceptions
except ImportError:
    sys.exit("s3bench.py needs boto3 (apt install python3-boto3)")

# (object size, how many) per round of the bench; about 270 MiB written in all
ROUNDS = ((4096, 2000), (64 * 1024, 1000), (1024 * 1024, 200))
CONCURRENCY = 16       # parallel requests in the throughput phases
SINGLE = 100           # objects in the one-at-a-time latency phases
BIG_MB = 256           # the large object, uploaded in 16 MiB parts
OUTAGE_SIZE = 64 * 1024
RATE = 50              # objects a second at most in `write`, as outage.py


def client(args, attempts, read_timeout=60):
    with open(args.creds) as f:
        key_id, secret = f.read().strip().split(":", 1)
    kw = dict(s3={"addressing_style": "path"}, retries={"max_attempts": attempts, "mode": "standard"},
              max_pool_connections=64, connect_timeout=10, read_timeout=read_timeout)
    try:  # botocore 1.36 and later add checksums by default, which not every S3 implementation accepts
        cfg = botocore.config.Config(request_checksum_calculation="when_required",
                                     response_checksum_validation="when_required", **kw)
    except TypeError:
        cfg = botocore.config.Config(**kw)
    s3 = boto3.client("s3", endpoint_url=args.endpoint, region_name=args.region, aws_access_key_id=key_id,
                      aws_secret_access_key=secret, config=cfg)
    if args.create_bucket:
        try:
            s3.head_bucket(Bucket=args.bucket)
        except botocore.exceptions.ClientError:
            s3.create_bucket(Bucket=args.bucket)
    return s3


def code(e):
    if isinstance(e, botocore.exceptions.ClientError):
        return e.response.get("Error", {}).get("Code") or str(e.response.get("ResponseMetadata", {}).get("HTTPStatusCode"))
    return type(e).__name__


def timed(fn, items, conc):
    """Runs fn on each item with conc threads; returns the phase's numbers."""
    lat, errors, first = [], 0, None

    def one(x):
        t = time.perf_counter()
        fn(x)
        return time.perf_counter() - t

    t0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(conc) as ex:
        futs = [ex.submit(one, x) for x in items]
        for f in futs:
            try:
                lat.append(f.result())
            except Exception as e:  # noqa: BLE001 - every failure counts, whatever the client raises
                errors += 1
                first = first or f"{code(e)}: {e}"
    secs = time.perf_counter() - t0
    lat.sort()
    pct = lambda p: round(lat[min(len(lat) - 1, int(len(lat) * p))] * 1000, 2) if lat else None  # noqa: E731
    return {"n": len(items), "seconds": round(secs, 3), "ops": round(len(lat) / secs, 1) if secs else None,
            "p50_ms": pct(0.5), "p99_ms": pct(0.99), "errors": errors, "error": first}


def bench(args, out):
    s3 = client(args, attempts=3)
    b, pre = args.bucket, args.prefix + "bench/"
    rec = open(out, "a", buffering=1)

    def emit(phase, size, conc, res):
        res = {"phase": phase, "size": size, "conc": conc, **res}
        if size and res["ops"]:
            res["mib_s"] = round(res["ops"] * size / 2**20, 1)
        rec.write(json.dumps(res) + "\n")
        print(f"  {phase:<12} {size or '':>8} x{conc:<3} {res['ops'] or 0:>9,.1f}/s  p50 {res['p50_ms']} ms"
              f"  p99 {res['p99_ms']} ms  errors {res['errors']}" + (f" ({res['error']})" if res["error"] else ""),
              file=sys.stderr)

    for size, n in ROUNDS:
        keys = [f"{pre}{size}/{i:06}" for i in range(n)]
        put = lambda k: s3.put_object(Bucket=b, Key=k, Body=random.randbytes(size))  # noqa: E731
        get = lambda k: s3.get_object(Bucket=b, Key=k)["Body"].read()  # noqa: E731
        emit("put", size, CONCURRENCY, timed(put, keys, CONCURRENCY))
        emit("get", size, CONCURRENCY, timed(get, keys, CONCURRENCY))
        emit("head", size, CONCURRENCY, timed(lambda k: s3.head_object(Bucket=b, Key=k), keys, CONCURRENCY))
        emit("get", size, 1, timed(get, keys[:SINGLE], 1))
        if size == ROUNDS[0][0]:
            def listing(_):
                for page in s3.get_paginator("list_objects_v2").paginate(Bucket=b, Prefix=f"{pre}{size}/"):
                    page.get("Contents")
            emit("list", None, 1, timed(listing, [0], 1))
        single = [f"{pre}{size}/single-{i:04}" for i in range(SINGLE)]
        emit("put", size, 1, timed(put, single, 1))

        def put_head(k):
            put(k)
            s3.head_object(Bucket=b, Key=k)
        emit("put+head", size, 1, timed(put_head, [k + "-v" for k in single], 1))
        rest = single + [k + "-v" for k in single]
        emit("delete", size, CONCURRENCY, timed(lambda k: s3.delete_object(Bucket=b, Key=k), keys + rest, CONCURRENCY))

    big = f"{pre}big"
    xfer = boto3.s3.transfer.TransferConfig(multipart_chunksize=16 * 2**20, max_concurrency=8)
    data = random.randbytes(BIG_MB * 2**20)
    res = timed(lambda _: s3.upload_fileobj(io.BytesIO(data), b, big, Config=xfer), [0], 1)
    emit("big_put", BIG_MB * 2**20, 8, res)
    res = timed(lambda _: s3.download_fileobj(b, big, io.BytesIO(), Config=xfer), [0], 1)
    emit("big_get", BIG_MB * 2**20, 8, res)
    s3.delete_object(Bucket=b, Key=big)


def content(key):
    return hashlib.shake_256(key.encode()).digest(OUTAGE_SIZE)


def write(args, acklog, events):
    # One attempt per PUT: the loop below retries every second, so the event log shows when failures start and stop.
    s3 = client(args, attempts=1, read_timeout=30)
    stop = False

    def on_term(*_):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, on_term)
    ack = open(acklog, "a", buffering=1)
    ev = open(events, "a", buffering=1)

    def event(kind, **kw):
        ev.write(json.dumps({"t": round(time.time(), 3), "event": kind, **kw}) + "\n")

    event("start")
    i, errors, failing_since = 0, 0, None
    due = time.monotonic()
    while not stop:
        due = max(due + 1 / RATE, time.monotonic())
        time.sleep(max(0.0, due - time.monotonic()))
        key = f"outage/{i:08}"
        try:
            s3.put_object(Bucket=args.bucket, Key=args.prefix + key, Body=content(key))
        except Exception as e:  # noqa: BLE001 - timeouts, connection errors and error statuses alike
            errors += 1
            if failing_since is None:
                failing_since = time.time()
                event("error", file=key, error=f"{code(e)}: {e}"[:300])
            time.sleep(1)
            continue
        if failing_since is not None:
            event("recovered", file=key, errors=errors, seconds=round(time.time() - failing_since, 1))
            failing_since = None
        ack.write(key + "\n")
        i += 1
    event("stop", files=i, errors=errors)


def verify(args, acklog):
    s3 = client(args, attempts=5)
    with open(acklog) as f:
        keys = [line.strip() for line in f if line.strip()]
    result = {"acked": len(keys), "ok": 0, "missing": 0, "corrupt": 0, "unreadable": 0, "examples": []}

    def check(key):
        try:
            data = s3.get_object(Bucket=args.bucket, Key=args.prefix + key)["Body"].read()
        except botocore.exceptions.ClientError as e:
            return ("missing" if code(e) in ("NoSuchKey", "404") else "unreadable"), f"{key} ({code(e)})"
        except Exception as e:  # noqa: BLE001
            return "unreadable", f"{key} ({code(e)})"
        return ("ok" if data == content(key) else "corrupt"), key

    with concurrent.futures.ThreadPoolExecutor(CONCURRENCY) as ex:
        for kind, what in ex.map(check, keys):
            result[kind] += 1
            if kind != "ok" and len(result["examples"]) < 10:
                result["examples"].append(f"{kind}: {what}")
    print(json.dumps(result))
    return 0 if result["ok"] == len(keys) else 1


def objects(s3, args):
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=args.bucket, Prefix=args.prefix):
        yield from page.get("Contents", [])


def du(args):
    s3 = client(args, attempts=5)
    print(sum(o["Size"] for o in objects(s3, args)) // 2**20)


def rm(args):
    if not args.prefix:
        sys.exit("rm needs a --prefix")
    s3 = client(args, attempts=5)
    keys = [o["Key"] for o in objects(s3, args)]
    for i in range(0, len(keys), 1000):
        batch = keys[i:i + 1000]
        try:
            s3.delete_objects(Bucket=args.bucket, Delete={"Objects": [{"Key": k} for k in batch], "Quiet": True})
        except botocore.exceptions.ClientError:
            for k in batch:
                s3.delete_object(Bucket=args.bucket, Key=k)
    print(f"deleted {len(keys)} objects under {args.prefix}", file=sys.stderr)


def probe(args):
    s3 = client(args, attempts=2)
    b, k = args.bucket, args.prefix + "probe/object"

    def check(name, fn):
        try:
            print(f"  {name}: {fn()}")
        except Exception as e:  # noqa: BLE001
            print(f"  {name}: failed, {code(e)}: {e}"[:300])

    check("PUT", lambda: s3.put_object(Bucket=b, Key=k, Body=b"0123456789") and "ok")
    check("ranged GET", lambda: "ok" if s3.get_object(Bucket=b, Key=k, Range="bytes=2-4")["Body"].read() == b"234"
          else "returned the wrong bytes")

    # ZeroFS (SlateDB) fences writers with both: each must let the right condition through and refuse the wrong one.
    # Without them it needs Redis (conditional_put, S3_CONDITIONAL_PUT=no).
    def put_if(key, header, value):  # "ok", "412", or another error code
        hdr = lambda request, **_: request.headers.__setitem__(header, value)  # noqa: E731
        s3.meta.events.register("before-sign.s3.PutObject", hdr)
        try:
            s3.put_object(Bucket=b, Key=key, Body=b"x")
            return "ok"
        except botocore.exceptions.ClientError as e:
            return "412" if code(e) in ("PreconditionFailed", "412") else code(e)
        finally:
            s3.meta.events.unregister("before-sign.s3.PutObject", hdr)

    def conditional(cases):
        def run():
            got = [(what, want, put_if(*args)) for what, want, args in cases]
            bad = [f"{what}: {r}, not {want}" for what, want, r in got if r != want]
            return "supported" if not bad else "NOT SUPPORTED, " + "; ".join(bad)
        return run
    fresh = k + "-new"
    check("conditional PUT, If-None-Match: *", conditional([
        ("new key", "ok", (fresh, "If-None-Match", "*")),
        ("existing key", "412", (k, "If-None-Match", "*"))]))
    check("DELETE", lambda: s3.delete_object(Bucket=b, Key=fresh) and "ok")
    check("conditional PUT, If-Match", lambda: conditional([
        ("current ETag", "ok", (k, "If-Match", s3.head_object(Bucket=b, Key=k)["ETag"])),
        ("wrong ETag", "412", (k, "If-Match", '"0123456789abcdef0123456789abcdef"'))])())

    def multipart():
        up = s3.create_multipart_upload(Bucket=b, Key=k + "-mp")["UploadId"]
        parts = [{"PartNumber": n, "ETag": s3.upload_part(Bucket=b, Key=k + "-mp", UploadId=up, PartNumber=n,
                                                           Body=os.urandom(5 * 2**20))["ETag"]} for n in (1, 2)]
        s3.complete_multipart_upload(Bucket=b, Key=k + "-mp", UploadId=up, MultipartUpload={"Parts": parts})
        size = s3.head_object(Bucket=b, Key=k + "-mp")["ContentLength"]
        s3.delete_object(Bucket=b, Key=k + "-mp")
        return "ok" if size == 10 * 2**20 else f"wrong size {size}"
    check("multipart", multipart)
    s3.delete_object(Bucket=b, Key=k)


def main():
    p = argparse.ArgumentParser(usage=__doc__.splitlines()[0].split(": ", 1)[1])
    for opt in ("--endpoint", "--region", "--bucket", "--creds"):
        p.add_argument(opt, required=True)
    p.add_argument("--prefix", default="")
    p.add_argument("--create-bucket", action="store_true")
    p.add_argument("command", choices=("bench", "write", "verify", "du", "rm", "probe"))
    p.add_argument("files", nargs="*")
    args = p.parse_args()
    want = {"bench": 1, "write": 2, "verify": 1}.get(args.command, 0)
    if len(args.files) != want:
        p.error(f"{args.command} takes {want} file argument(s)")
    if args.command == "bench":
        bench(args, *args.files)
    elif args.command == "write":
        write(args, *args.files)
    elif args.command == "verify":
        sys.exit(verify(args, *args.files))
    else:
        {"du": du, "rm": rm, "probe": probe}[args.command](args)


if __name__ == "__main__":
    main()

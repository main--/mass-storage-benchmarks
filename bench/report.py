#!/usr/bin/env python3
"""Summarises a storage benchmark run as Markdown: report.py RUN_DIR. Also writes RUN_DIR/report.md."""
import json
import os
import sys

ORDER = ("local cifs sftp current loop-luks-cifs loop-luks-cifs-wt nbdkit nbdkit-fua nbdkit-fua4 nbdkit-cifs-fua nbdkit-cifs-rr nbdkit-cifs-wt nbdkit-cifs-dio nbdkit-wc "
         "qcow-cifs qcow-ssh jfs-sqlite-wb jfs-redis-wb jfs-redis s3backer zerofs s3-hetzner s3-rclone s3-versitygw").split()


def fio(case_dir, name):
    try:
        with open(os.path.join(case_dir, f"block-{name}.json")) as f:
            job = json.load(f)["jobs"][0]
    except (OSError, ValueError, KeyError, IndexError):
        return None
    return None if job.get("error") else job


def num(v, digits=0):
    if v is None:
        return "–"
    return f"{v:,.{digits}f}"


def block_row(d):
    def get(name, rw, fn):
        job = fio(d, name)
        try:
            return fn(job[rw]) if job else None
        except (KeyError, TypeError, ZeroDivisionError):
            return None
    return [
        num(get("seqwrite", "write", lambda s: s["bw_bytes"] / 1e6)),
        num(get("seqread", "read", lambda s: s["bw_bytes"] / 1e6)),
        num(get("randread-qd32", "read", lambda s: s["iops"])),
        num(get("randread-qd1", "read", lambda s: s["lat_ns"]["mean"] / 1e6), 3),
        num(get("randread-qd1", "read", lambda s: s["clat_ns"]["percentile"]["99.000000"] / 1e6), 3),
        num(get("randwrite-qd32", "write", lambda s: s["iops"])),
        num(get("syncwrite-qd1", "write", lambda s: 1000 / s["iops"]), 3),
    ]


def fs_phases(d):
    phases = {}
    try:
        with open(os.path.join(d, "fs.jsonl")) as f:
            for line in f:
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                phases[rec["phase"]] = rec
    except OSError:
        pass
    return phases


def s3_phases(d):
    phases = {}
    try:
        with open(os.path.join(d, "s3.jsonl")) as f:
            for line in f:
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                phases[(rec["phase"], rec["size"], rec["conc"])] = rec
    except OSError:
        pass
    return phases


def s3cell(rec, latency):
    """ops/s, with p50/p99 ms for the one-at-a-time phases"""
    if rec is None:
        return "–"
    if rec["errors"] and not rec["ops"]:
        return "err"
    cell = num(rec["ops"])
    if latency:
        cell += f" ({num(rec['p50_ms'], 1)}/{num(rec['p99_ms'], 1)})"
    return cell + (" err" if rec["errors"] else "")


def rate(p, name):
    rec = p.get(name)
    if rec is None:
        return "–"
    return num(rec["rate"]) if rec["ok"] else "err"


def secs(p, name):
    rec = p.get(name)
    if rec is None:
        return "–"
    return num(rec["seconds"], 1) if rec["ok"] else "err"


def table(header, rows):
    out = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    out += ["| " + " | ".join(r) + " |" for r in rows]
    return out


def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def main():
    run = sys.argv[1].rstrip("/")
    present = [c for c in os.listdir(run) if os.path.isdir(os.path.join(run, c))]
    cases = [c for c in ORDER if c in present] + sorted(c for c in present if c not in ORDER)
    api = lambda c: c.startswith("s3-")  # noqa: E731  S3 API cases: no block device or filesystem
    stacks = [c for c in cases if not api(c)]
    out = [f"# Storage benchmark {os.path.basename(run)}", "", "```", read(os.path.join(run, "env.txt")), "```", ""]

    out += ["## Block device", "",
            "fio on the case's block device, direct I/O, region of BLOCK_REGION. For filesystem-only cases "
            "(cifs, current, jfs-*) the device is a loop device on a file in that filesystem.", ""]
    out += table(["case", "seq write MB/s", "seq read MB/s", "4k rand read IOPS qd32", "4k rand read ms qd1",
                  "p99 ms", "4k rand write IOPS qd32", "4k write+flush ms qd1"],
                 [[c] + block_row(os.path.join(run, c)) for c in stacks])

    out += ["", "## Filesystem: small files", "",
            "Per second. `cold` means the page cache was dropped first. `durable` writes, fsyncs and renames each "
            "file and fsyncs its directory. `chown` is what kubelet does for `fsGroup`.", ""]
    rows = []
    for c in stacks:
        p = fs_phases(os.path.join(run, c))
        rows.append([c] + [rate(p, n) for n in
                           ("create", "durable_create", "stat_cold", "read_cold", "chown_cold", "rename", "delete")])
    out += table(["case", "create", "durable", "stat cold", "read cold", "chown cold", "rename", "delete"], rows)

    out += ["", "## Filesystem: tree and large file", "",
            "Tree: regular files from TREE_SRC, in seconds. Large file: MiB/s, the write includes its fsync. "
            "Drain: seconds until a write-back cache had uploaded everything, and how much that was. "
            "Discard: the image's space on the box in MiB, after a first `fstrim`, with 1 GiB written, and after "
            "deleting it and `fstrim` again.", ""]
    rows = []
    for c in stacks:
        d = os.path.join(run, c)
        p = fs_phases(d)
        drain = dict(kv.split("=", 1) for kv in read(os.path.join(d, "drain.txt")).split() if "=" in kv)
        drain_txt = "–"
        if drain:
            drain_txt = f"{drain.get('seconds', '?')} s / {int(drain.get('bytes', 0)) / 2**20:,.0f} MiB"
        disc = dict(kv.split("=", 1) for kv in read(os.path.join(d, "discard.txt")).split() if "=" in kv)
        disc_txt = "–"
        if disc:
            disc_txt = f"{disc.get('before', '?')} → {disc.get('full', '?')} → {disc.get('after', '?')}"
            if disc.get("discard_max_bytes") == "0":
                disc_txt += " (no discard)"
        rows.append([c, secs(p, "tree_extract"), secs(p, "tree_stat_cold"), secs(p, "tree_delete"),
                     rate(p, "big_write"), rate(p, "big_read_cold"), drain_txt, disc_txt])
    out += table(["case", "tree extract s", "tree stat cold s", "tree delete s", "write MiB/s", "read cold MiB/s",
                  "drain", "discard MiB"], rows)

    s3cases = [c for c in cases if api(c) or s3_phases(os.path.join(run, c))]
    if s3cases:
        out += ["", "## S3 API", "",
                "s3bench.py: objects per second, and in brackets the median and 99th percentile in ms. x16: 16 "
                "requests in parallel; x1: one at a time. put+head is a PUT followed by a HEAD, as Stalwart writes "
                "by default. Large: one 256 MiB object in 16 MiB parts, MiB/s.", ""]
        cols = [("put", 4096, 16), ("put", 4096, 1), ("put+head", 4096, 1), ("get", 4096, 16), ("get", 4096, 1),
                ("head", 4096, 16), ("list", None, 1), ("delete", 4096, 16), ("put", 65536, 16),
                ("get", 65536, 16), ("put", 1048576, 16), ("get", 1048576, 16)]
        label = lambda size: "" if not size else f"{size // 2**20}M" if size >= 2**20 else f"{size // 1024}k"  # noqa: E731
        head = ["case"] + [f"{ph} {label(size)} x{conc}".replace("  ", " ") for ph, size, conc in cols] \
            + ["large put MiB/s", "large get MiB/s"]
        rows = []
        for c in s3cases:
            p = s3_phases(os.path.join(run, c))
            row = [c]
            for key in cols:
                rec = p.get(key)
                if key[0] == "list":
                    row.append(num(rec["seconds"] * 1000) + " ms" if rec and not rec["errors"] else "–")
                else:
                    row.append(s3cell(rec, key[2] == 1))
            for big in ("big_put", "big_get"):
                rec = next((r for k, r in p.items() if k[0] == big), None)
                row.append(num(rec.get("mib_s")) if rec and not rec["errors"] else ("err" if rec else "–"))
            rows.append(row)
        out += table(head, rows)

    out += ["", "## Stacks and errors", ""]
    for c in cases:
        d = os.path.join(run, c)
        stack = read(os.path.join(d, "stack.txt")).replace("\n", "; ") or "(not set up)"
        out.append(f"- **{c}**: {stack}")
        for name, rec in fs_phases(d).items():
            if not rec["ok"]:
                out.append(f"  - {name}: {rec['error']}")
        missing = [n for n in ("seqwrite", "seqread", "randread-qd32", "randread-qd1", "randwrite-qd32", "syncwrite-qd1")
                   if fio(d, n) is None]
        if missing and not api(c):
            out.append(f"  - fio failed or missing: {', '.join(missing)} (see log.txt)")
        for key, rec in s3_phases(d).items():
            if rec["errors"]:
                out.append(f"  - S3 {' '.join(str(k) for k in key if k)}: {rec['errors']} errors, e.g. {rec['error']}")
        info = read(os.path.join(d, "nbdinfo.txt"))
        flags = [l.strip() for l in info.splitlines() if l.strip().startswith(("can_flush", "can_fua", "can_multi_conn"))]
        if flags:
            out.append(f"  - nbdkit: {', '.join(flags)}")

    text = "\n".join(out) + "\n"
    with open(os.path.join(run, "report.md"), "w") as f:
        f.write(text)
    print(text)


if __name__ == "__main__":
    main()

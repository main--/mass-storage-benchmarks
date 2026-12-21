#!/usr/bin/env python3
"""Filesystem workload for the storage benchmark: fsbench.py --dir DIR --out FILE [options].

Runs timed phases in DIR/fsbench and appends one JSON line per phase to FILE. It creates only regular
files and directories: no symlinks or hard links, which the Storage Box chain must not get
(the old chain's fuse-overlayfs breaks on them). Cold phases drop the host's page cache first, so it must run as root.
"""
import argparse
import json
import os
import shutil
import stat
import subprocess
import sys
import time


class Bench:
    def __init__(self, args):
        self.a = args
        self.root = os.path.join(args.dir, "fsbench")
        self.small = os.path.join(self.root, "small")
        self.out = open(args.out, "a")
        self.extra = {}

    def emit(self, rec):
        rec.update(self.extra)
        self.extra = {}
        self.out.write(json.dumps(rec) + "\n")
        self.out.flush()
        if rec["ok"]:
            print(f"  {rec['phase']:<16} {rec['seconds']:>9.2f} s  {rec['rate']} {rec['unit']}/s", file=sys.stderr)
        else:
            print(f"  {rec['phase']:<16} FAILED: {rec['error']}", file=sys.stderr)

    def sync(self):
        subprocess.run(["sync", "-f", self.root], check=True)

    def drop(self):
        if self.a.drop_caches:
            os.sync()
            with open("/proc/sys/vm/drop_caches", "w") as f:
                f.write("3\n")

    def phase(self, name, unit, fn, cold=False):
        if cold:
            self.drop()
        t0 = time.monotonic()
        try:
            amount = fn()
        except Exception as e:  # record and carry on with the next phase
            self.emit({"phase": name, "ok": False, "seconds": round(time.monotonic() - t0, 3),
                       "error": f"{type(e).__name__}: {e}"})
            return False
        dt = time.monotonic() - t0
        self.emit({"phase": name, "ok": True, "seconds": round(dt, 3), "amount": amount, "unit": unit,
                   "rate": round(amount / dt, 1) if dt > 0 else None})
        return True

    # Small files, spread over a few directories like mail blobs or media.
    def paths(self, suffix=""):
        for d in range(self.a.dirs):
            dp = os.path.join(self.small, f"d{d:03}")
            for i in range(d, self.a.files, self.a.dirs):
                yield os.path.join(dp, f"f{i:06}{suffix}")

    def create(self):
        payload = os.urandom(self.a.file_size)
        for d in range(self.a.dirs):
            os.makedirs(os.path.join(self.small, f"d{d:03}"))
        for p in self.paths():
            with open(p, "xb") as f:
                f.write(payload)
        self.sync()
        return self.a.files

    def walk_stat(self, top):
        n = 0
        for dirpath, dirnames, filenames in os.walk(top):
            for name in dirnames + filenames:
                os.lstat(os.path.join(dirpath, name))
                n += 1
        return n

    def read_all(self):
        n = 0
        for p in self.paths():
            with open(p, "rb") as f:
                while f.read(1 << 20):
                    pass
            n += 1
        return n

    def chown_all(self):
        """What kubelet does for fsGroup: change the group, add group rw, setgid on directories."""
        n = 0
        for dirpath, dirnames, filenames in os.walk(self.small):
            for name in dirnames + filenames:
                p = os.path.join(dirpath, name)
                st = os.lstat(p)
                os.lchown(p, -1, 2000)
                os.chmod(p, stat.S_IMODE(st.st_mode) | 0o060 | (0o2000 if stat.S_ISDIR(st.st_mode) else 0))
                n += 1
        self.sync()
        return n

    def rename_all(self):
        n = 0
        for p in self.paths():
            os.rename(p, p + ".r")
            n += 1
        self.sync()
        return n

    def delete_tree(self, top):
        n = 0
        for dirpath, dirnames, filenames in os.walk(top, topdown=False):
            for name in filenames:
                os.unlink(os.path.join(dirpath, name))
                n += 1
            for name in dirnames:
                os.rmdir(os.path.join(dirpath, name))
                n += 1
        os.rmdir(top)
        self.sync()
        return n

    def durable_create(self):
        """Write a temporary file, fsync it, rename it into place, fsync the directory."""
        d = os.path.join(self.root, "durable")
        os.makedirs(d)
        payload = os.urandom(self.a.file_size)
        dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
        dir_fsync = True
        try:
            for i in range(self.a.sync_files):
                tmp = os.path.join(d, f".tmp{i:06}")
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
                try:
                    os.write(fd, payload)
                    os.fsync(fd)
                finally:
                    os.close(fd)
                os.rename(tmp, os.path.join(d, f"m{i:06}"))
                if dir_fsync:
                    try:
                        os.fsync(dfd)
                    except OSError:
                        dir_fsync = False
        finally:
            os.close(dfd)
        self.extra["dir_fsync"] = dir_fsync
        return self.a.sync_files

    def tree_extract(self):
        dest = os.path.join(self.root, "tree")
        os.makedirs(dest)
        subprocess.run(["tar", "-xf", self.a.tree, "-C", dest, "--no-same-owner"], check=True)
        self.sync()
        return 1

    def big_write(self):
        buf = os.urandom(1 << 20)
        with open(os.path.join(self.root, "big"), "xb") as f:
            for _ in range(self.a.big_mb):
                f.write(buf)
            f.flush()
            os.fsync(f.fileno())
        return self.a.big_mb

    def big_read(self):
        n = 0
        with open(os.path.join(self.root, "big"), "rb") as f:
            while chunk := f.read(1 << 20):
                n += len(chunk)
        return round(n / (1 << 20))


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--dir", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--files", type=int, default=2000)
    p.add_argument("--dirs", type=int, default=20)
    p.add_argument("--file-size", type=int, default=4096)
    p.add_argument("--sync-files", type=int, default=200)
    p.add_argument("--tree", help="tar file to extract, regular files only")
    p.add_argument("--big-mb", type=int, default=1024)
    p.add_argument("--drop-caches", type=int, default=1)
    b = Bench(p.parse_args())

    if os.path.lexists(b.root):
        shutil.rmtree(b.root)
    os.makedirs(b.root)
    try:
        if b.phase("create", "files", b.create):
            b.phase("stat_cold", "entries", lambda: b.walk_stat(b.small), cold=True)
            b.phase("read_cold", "files", b.read_all, cold=True)
            b.phase("chown_cold", "entries", b.chown_all, cold=True)
            b.phase("rename", "files", b.rename_all)
        b.phase("delete", "entries", lambda: b.delete_tree(b.small))

        if b.phase("durable_create", "files", b.durable_create):
            shutil.rmtree(os.path.join(b.root, "durable"))

        if b.a.tree:
            tree = os.path.join(b.root, "tree")
            if b.phase("tree_extract", "runs", b.tree_extract):
                b.phase("tree_stat_cold", "entries", lambda: b.walk_stat(tree), cold=True)
            b.phase("tree_delete", "entries", lambda: b.delete_tree(tree))

        if b.phase("big_write", "MiB", b.big_write):
            b.phase("big_read_cold", "MiB", b.big_read, cold=True)
    finally:
        shutil.rmtree(b.root, ignore_errors=True)


if __name__ == "__main__":
    main()

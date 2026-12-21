# Mass storage benchmarks

Ways to get encrypted, cheap storage for a single Linux host out of a [Hetzner Storage
Box](https://www.hetzner.com/storage/storage-box/), measured. The host runs a one-node K3s cluster, and its volumes
for files (mail blobs, uploads, small app state) used to live on the box behind a chain of CIFS, ecryptfs and
fuse-overlayfs. That chain was slow with small files, so these tests looked for a replacement that is:

- **encrypted** on the host, so the box only ever sees ciphertext;
- **fast enough with many small files**;
- **safe in outages:** when the box goes away and comes back, writes wait and resume by themselves, with no manual
  remount and nothing lost that was acknowledged;
- **able to free space:** deleted data must be discarded on the box, or the image only ever grows.

The suite is in [`bench/`](bench/README.md). Results here are the final numbers per case; the raw data isn't
published.

## Result

**`nbdkit-cifs-dio`:** nbdkit's file plugin serving an image on the box over CIFS, opened `O_DIRECT | O_DSYNC`, with
nbdkit's `retry-request` filter; the kernel's NBD client; LUKS2; XFS. It passed both outage tests and the kill switch
with every acknowledged write intact, frees space on `fstrim`, and writes as fast as anything on the network:

| | old chain | `nbdkit-cifs-dio` |
|---|---|---|
| small files created/s | 82 | 15,935 |
| small files created durably/s | 48 | 164 |
| tree of 2,000 files extracted | 32 s | 0.3 s |
| 4k random writes/s, queue depth 32 | 804 | 22,054 |

Hetzner Object Storage does no better, as a place for the block device or as an S3 API for a service's blobs: see
[below](#hetzner-object-storage-and-s3-apis).

## Setup

- **Host:** Debian 13, Linux 6.12.111, 20 CPUs, 62 GiB of memory; nbdkit 1.42.3, fio 3.39, cryptsetup 2.7.5, qemu
  10.0.13, JuiceFS 1.4.2.
- **Box:** a Storage Box of its own, about 0.33 ms away; everything on the network peaks at about 1 Gbit/s.
- **Settings:** 20 GiB sparse images, fio on a 2 GiB region for 30 s per job, 2,000 small files of 4 KiB (200 of them
  durable), one NBD connection unless noted. Cold phases drop the page cache first.
- **When:** 2026-11-26 to 2026-12-02, on the host. Each case below shows its latest run. The S3 cases ran on
  2026-12-21, in the suite's container image, with `nbdkit-cifs-dio` again for comparison: its block numbers came
  within a few percent of the earlier runs; durable creates varied between 164 and 290 a second across runs.

## Cases

| Case | Stack |
|---|---|
| `local` | ceiling: loop on a file on the host's root filesystem, LUKS2, XFS |
| `cifs` | the box over CIFS, no encryption |
| `sftp` | the box over SFTP (nbdkit's ssh plugin, NBD), no encryption |
| `current` | the old chain: CIFS, ecryptfs, fuse-overlayfs |
| `loop-luks-cifs` | loop device on an image in a `soft` CIFS mount, LUKS2, XFS |
| `loop-luks-cifs-wt` | as `loop-luks-cifs`, on a `hard` mount, the image opened `O_DSYNC` (write-through on the box) |
| `nbdkit` | nbdkit ssh plugin with the `retry` filter, NBD, LUKS2, XFS |
| `nbdkit-fua` | as `nbdkit`, every write followed by a flush on the box (`fua` filter, `fuamode=force`) |
| `nbdkit-fua4` | as `nbdkit-fua`, with 4 NBD connections |
| `nbdkit-cifs-fua` | as `nbdkit-fua`, nbdkit's file plugin on an image in the `soft` CIFS mount |
| `nbdkit-cifs-rr` | as `nbdkit-cifs-fua`, with `retry-request` instead of `retry` |
| `nbdkit-cifs-wt` | as `nbdkit-cifs-rr`, the image opened `O_DSYNC` |
| `nbdkit-cifs-dio` | as `nbdkit-cifs-wt`, also `O_DIRECT`, without `fuamode=force` |
| `nbdkit-wc` | as `nbdkit-fua`, with a 2 GiB local dm-writecache under LUKS2 |
| `qcow-cifs`, `qcow-ssh` | qcow2 with LUKS encryption via qemu-nbd, on a CIFS image or over qemu's SFTP driver |
| `jfs-sqlite-wb`, `jfs-redis-wb`, `jfs-redis` | JuiceFS over SFTP, SQLite or Redis metadata, with or without writeback |

## Block device

fio with direct I/O on the case's block device. For `cifs`, `current` and `jfs-*`, a loop device on a file in their
filesystem. Reads far above the link's speed (`current`, `nbdkit-cifs-fua`, `-rr`, `-wt`) came from a copy of the
image in the host's page cache, not from the box.

| case | seq write MB/s | seq read MB/s | 4k rand read IOPS qd32 | 4k rand read ms qd1 | p99 ms | 4k rand write IOPS qd32 | 4k write+flush ms qd1 |
|---|---|---|---|---|---|---|---|
| local | 3,377 | 5,533 | 235,216 | 0.095 | 0.181 | 132,659 | 1.367 |
| cifs | 104 | 107 | 23,608 | 0.345 | 0.594 | 15,306 | 0.856 |
| sftp | 85 | 79 | 2,455 | 0.500 | 0.922 | 2,596 | 1.143 |
| current | 92 | 2,962 | 2,053 | 0.547 | 1.204 | 804 | 4.069 |
| loop-luks-cifs | 93 | 115 | 27,112 | 0.416 | 0.676 | 20,997 | 1.143 |
| loop-luks-cifs-wt | 116 | 111 | 26,767 | 0.422 | 0.684 | 23,764 | 1.142 |
| nbdkit | 86 | 70 | 2,591 | 0.453 | 0.848 | 2,567 | 1.271 |
| nbdkit-fua | 78 | 68 | 2,615 | 0.501 | 0.905 | 1,210 | 1.164 |
| nbdkit-fua4 | 84 | 91 | 3,443 | 0.522 | 0.963 | 1,522 | 1.247 |
| nbdkit-cifs-fua | 84 | 2,465 | 2,184 | 0.527 | 0.938 | 916 | 1.409 |
| nbdkit-cifs-rr | 109 | 1,704 | 81,904 | 0.509 | 0.872 | 10,588 | 1.339 |
| nbdkit-cifs-wt | 84 | 1,473 | 86,139 | 0.534 | 0.930 | 1,366 | 2.007 |
| **nbdkit-cifs-dio** | 115 | 114 | 24,898 | 0.492 | 0.864 | 22,054 | 1.385 |
| nbdkit-wc | 2,120 | 298 | 4,380 | 0.320 | 0.840 | 89,736 | 1.154 |
| qcow-cifs | 101 | 99 | 22,556 | 0.646 | 1.106 | 23,364 | 1.583 |
| qcow-ssh | 75 | 25 | 2,387 | 0.550 | 0.971 | 2,533 | 1.282 |
| jfs-sqlite-wb | 3,377 | 3,102 | 9,163 | 0.152 | 0.569 | 1,283 | 0.894 |
| jfs-redis-wb | 3,520 | 3,517 | 8,668 | 0.145 | 0.545 | 377 | 3.619 |
| jfs-redis | 114 | 1,096 | 10,757 | 0.140 | 0.545 | 357 | 14.021 |

## Filesystem: small files

Per second. `durable` writes, fsyncs and renames each file and fsyncs its directory. `cold` means the page cache was
dropped first. `chown` is what the kubelet does for `fsGroup`.

| case | create | durable | stat cold | read cold | chown cold | rename | delete |
|---|---|---|---|---|---|---|---|
| local | 25,314 | 270 | 84,938 | 9,074 | 81,840 | 162,119 | 29,706 |
| cifs | 682 | 271 | 10,312 | 516 | 7,147 | 442 | 506 |
| sftp | 10,578 | 218 | 22,365 | 1,696 | 13,562 | 53,836 | 27,256 |
| current | 82 | 48 | 106 | 143 | 48 | 128 | 116 |
| loop-luks-cifs | 15,427 | 188 | 38,778 | 1,983 | 23,900 | 61,590 | 32,445 |
| loop-luks-cifs-wt | 15,672 | 158 | 32,781 | 1,773 | 27,439 | 86,635 | 38,863 |
| nbdkit | 12,266 | 204 | 27,305 | 1,789 | 20,495 | 68,649 | 36,540 |
| nbdkit-fua | 8,251 | 250 | 34,746 | 1,643 | 19,657 | 42,525 | 23,738 |
| nbdkit-fua4 | 11,400 | 256 | 31,771 | 1,580 | 16,501 | 45,473 | 27,524 |
| nbdkit-cifs-fua | 8,728 | 204 | 283,921 | 4,142 | 16,363 | 48,132 | 26,570 |
| nbdkit-cifs-rr | 12,397 | 221 | 24,164 | 3,846 | 19,026 | 69,194 | 32,702 |
| nbdkit-cifs-wt | 6,670 | 144 | 198,685 | 5,347 | 18,812 | 46,929 | 38,780 |
| **nbdkit-cifs-dio** | 15,935 | 164 | 22,490 | 1,819 | 22,958 | 100,119 | 32,669 |
| nbdkit-wc | 11,185 | 223 | 30,368 | 2,039 | 25,491 | 91,947 | 32,328 |
| qcow-cifs | 7,632 | 141 | 19,248 | 1,459 | 17,014 | 100,775 | 15,859 |
| qcow-ssh | 5,927 | 146 | 21,530 | 1,436 | 11,424 | 44,723 | 12,674 |
| jfs-sqlite-wb | 490 | 225 | 15,412 | 937 | 1,350 | 1,156 | 746 |
| jfs-redis-wb | 180 | 117 | 17,039 | 1,022 | 248 | 364 | 188 |
| jfs-redis | 105 | 90 | 8,073 | 1,087 | 254 | 392 | 184 |

## Filesystem: tree, large file, discard

Tree: 2,000 regular files from `/usr/share/doc`, in seconds. Large file: 1 GiB, MiB/s; the write includes its fsync.
Drain: how long a write-back cache took to upload afterwards. Discard: the image's space on the box in MiB after a
first `fstrim`, with 1 GiB written, and after deleting it and `fstrim` again; only measured from 2026-12-02, once the
test waited for XFS's background frees (see below).

| case | extract s | stat cold s | delete s | write MiB/s | read cold MiB/s | drain | discard MiB |
|---|---|---|---|---|---|---|---|
| local | 0.1 | 0.0 | 0.0 | 2,374 | 4,480 | – | – |
| cifs | 5.9 | 0.7 | 5.0 | 101 | 107 | – | – |
| sftp | 0.4 | 0.1 | 0.1 | 76 | 76 | – | – |
| current | 32.0 | 18.8 | 20.2 | 76 | 103 | – | – |
| loop-luks-cifs | 0.3 | 0.1 | 0.1 | 108 | 110 | – | 148 → 1172 → 148 |
| loop-luks-cifs-wt | 0.3 | 0.1 | 0.1 | 108 | 110 | – | – |
| nbdkit | 0.4 | 0.1 | 0.1 | 78 | 78 | – | none (SFTP can't punch holes) |
| nbdkit-fua | 0.5 | 0.1 | 0.1 | 75 | 78 | – | none |
| nbdkit-fua4 | 0.5 | 0.1 | 0.1 | 81 | 80 | – | none |
| nbdkit-cifs-fua | 0.5 | 0.1 | 0.1 | 80 | 110 | – | – |
| nbdkit-cifs-rr | 0.3 | 0.0 | 0.0 | 99 | 108 | – | 148 → 1172 → 148 |
| nbdkit-cifs-wt | 0.5 | 0.1 | 0.1 | 85 | 109 | – | 148 → 1172 → 148 |
| **nbdkit-cifs-dio** | 0.3 | 0.1 | 0.1 | 109 | 109 | – | 148 → 1172 → 148 |
| nbdkit-wc | 0.4 | 0.1 | 0.1 | 306 | 669 | 456 s, 2,040 MiB | – |
| qcow-cifs | 0.3 | 0.1 | 0.1 | 102 | 103 | – | – |
| qcow-ssh | 0.6 | 0.1 | 0.2 | 74 | 23 | – | – |
| jfs-sqlite-wb | 4.0 | 0.4 | 4.0 | 1,847 | 1,848 | 13 s, 154 MiB | – |
| jfs-redis-wb | 18.7 | 0.2 | 11.9 | 1,823 | 2,335 | 6 s, 22 MiB | – |
| jfs-redis | 23.5 | 0.1 | 12.0 | 105 | 108 | – | – |

## Outages

[`outage.py`](bench/outage.py) writes 50 files of 64 KiB a second; a file counts once it and its directory are
fsynced. An nftables rule drops every packet from the box for 2 minutes (within TCP's retransmissions and CIFS's
180 s before it declares the box dead) or 20 minutes (beyond both). The kill switch pulls the plug on purpose after 5
minutes with the box still blocked (`kill -9` nbdkit, then `nbd-client -d`), then attaches again once it's back.
"Passed" means no errors reached the writer (except at the kill switch), no write was acknowledged while the box was
away, `xfs_repair -n` was clean and every acknowledged file was intact.

| case | 2 minutes | 20 minutes | kill switch after 5 minutes |
|---|---|---|---|
| nbdkit-fua | passed, resumed after 95 s | passed, after 2 s | passed |
| nbdkit-fua4 | passed, after 97 s | passed, after 6 s | – |
| loop-luks-cifs-wt | **failed:** `EIO` at the reconnect, XFS shut down | resumed after 2 s, but one write got `EIO` | none: a `hard` mount can't be aborted |
| nbdkit-cifs-rr | passed, after 67 s | passed, after 2 s | passed |
| nbdkit-cifs-wt | passed, after 67 s | passed, after 2 s | passed |
| **nbdkit-cifs-dio** | passed, after 73 s | passed, after 10 s | passed |

After 2 minutes, writes waited for TCP's retransmission backoff (SFTP) or for CIFS's 180 s timeout to rebuild the
connection, hence the minute or so. Not run: `loop-luks-cifs` on a `soft` mount, which fails requests by design
after the timeout, and `nbdkit-cifs-fua`.

## What we learned

- **Small files need a local filesystem.** Anything that sends each file operation to the box (`cifs`, the old chain,
  JuiceFS) manages 80 to 700 creates a second; XFS on a network block device manages thousands, since the
  box then only sees block writes.
- **SFTP has no discard,** so an image behind nbdkit's ssh plugin only grows. Over CIFS, a punched hole frees the space
  on the box within seconds, and the box stores zeros for free.
- **`fstrim` right after deleting frees nothing at times:** XFS frees a deleted file's blocks in the background and
  skips any free extent that still holds uncommitted frees, however large (`fs/xfs/xfs_discard.c`). A `sync` first
  fixes it. In production that only delays freeing.
- **nbdkit's `retry` filter serializes requests;** `retry-request` retries each failed request on its own and keeps
  them parallel (10,600 random writes a second against 900).
- **A loop device on a `hard` CIFS mount is no way around NBD.** In Linux 6.12, `hard` only makes CIFS wait for the
  connection to come back; a write caught in the reconnect can still fail, since only `-EAGAIN` is retried, and the
  loop driver passes the `EIO` to XFS. A `hard` mount also has no kill switch: `umount -f` only wakes the waiting
  requests, which wait again.
- **SMB has no write verifier.** Its handles die with the session, and the client reopens the file on reconnect. A
  write followed by a flush (`fuamode=force`) can lose the write if the box restarts in between: the flush then goes to
  the reopened file and succeeds. Write-through (`O_DSYNC`, which CIFS turns into `CREATE_WRITE_THROUGH`, also on a
  reopen) makes the write itself durable, if the box honours it.
- **Buffered `O_DSYNC` writes go one at a time on CIFS:** Linux 6.12 waits for the box while it holds the file's
  inode lock, then adds an SMB flush (`netfs_perform_write`, `cifs_strict_fsync`). Random writes fell from 10,600 to
  1,400 a second (`nbdkit-cifs-wt`). With `O_DIRECT` the lock is shared and the flush is gone: 22,000 (`-dio`).
- **nbdkit's file plugin stops trimming silently** on its first `EOPNOTSUPP`, so production needs an alert when the
  box's usage drifts above the filesystem's.
- **The kill switch for NBD** is `kill -9` of nbdkit, then `nbd-client -d`. `nbd-client -d` alone hangs while a
  request is stuck in a retry filter.

## Not known

- Whether the box honours write-through and whether its fsync reaches its disks. Nothing on the client can tell.
- What happens when the box restarts and loses writes it had acknowledged.

## Hetzner Object Storage and S3 APIs

Two more questions, with a bucket in Hetzner's `hel1` location and s3backer 2.1.6, ZeroFS 2.3.7, rclone 1.76.0 and
versitygw 1.11.0. The answer to both is no.

**Is Hetzner Object Storage a better place for the block device than the box?** `s3backer`: s3backer's nbdkit plugin,
one object per 64 KiB block, LUKS2, XFS. `zerofs`: ZeroFS, its own encryption, a local cache and an LSM tree in the
bucket, NBD, XFS. Both are slower than `nbdkit-cifs-dio` everywhere but ZeroFS's sequential fio numbers, which its
local cache takes in:

| case | seq write MB/s | seq read MB/s | 4k rand read IOPS qd32 | 4k write+flush ms qd1 | create/s | durable/s | 1 GiB write MiB/s | discard MiB |
|---|---|---|---|---|---|---|---|---|
| s3backer | 39 | 35 | 606 | 27.9 | 3,879 | 19 | 18 | 149 → 1173 → 149 |
| zerofs | 119 | 119 | 256 | 96.5 | 4,361 | 0.4 | 16 | 7641 → 10293 → 10294 |
| nbdkit-cifs-dio, same day | 117 | 111 | 25,784 | 1.1 | 18,373 | 290 | 110 | 148 → 1172 → 148 |

**Can a service skip the block device and keep its blobs in S3?** Mail servers like Stalwart can. `s3-hetzner`:
Hetzner Object Storage itself. `s3-rclone`: `rclone serve s3` on the box over SFTP, one file per object, no cache.
`s3-versitygw`: versitygw's posix backend with `--fsync` on XFS on `nbdkit-cifs-dio`. Objects of random bytes, like
encrypted blobs. Medians in ms, one request at a time unless noted:

| case | PUT 4k | PUT 4k, then HEAD | GET 4k | PUT 1M | PUT 4k x16, /s | GET 4k x16, /s | LIST 2,000 keys | 256 MiB put / get, MiB/s |
|---|---|---|---|---|---|---|---|---|
| s3-hetzner | 16.8 | 21.5 | 7.9 | 44.2 | 203 | 181 | 164 | 102 / 102 |
| s3-rclone | 10.1 | 7.0 | 4.7 | 23.6 | 182 | 516 | 148 | 102 / 77 |
| s3-versitygw | 10.1 | 9.7 | 1.0 | 23.3 | 233 | 496 | 121 | 102 / 102 |

Each is fast enough for one host's mail, but none is faster than a filesystem: on `nbdkit-cifs-dio`, a file written,
fsynced and renamed, with its directory fsynced, took 3.4 ms (290 a second). A service that can keep its blobs on a
filesystem is better off on that, with nothing in between. The outage test wasn't run for these cases.

Learned on the way:

- **Hetzner Object Storage rejects `If-Match`, even with the current ETag;** `If-None-Match: *` works. ZeroFS needs both
  to fence writers, so on Hetzner it also needs Redis. `bench.sh probe` checks both ways.
- **ZeroFS waits for uploads on every fsync:** 2.7 s per durable file. Deleted data wasn't freed within three minutes
  of `fstrim`, and the bucket held 7.5 GiB after the first one, for a 20 GiB device of which fio had written 2 GiB.
- **s3backer works and frees space** (a trim deletes the block's object), but each flush means uploads: 28 ms for a 4k
  write and flush. Its own block cache survives dropping the page cache, so its cold reads (and ZeroFS's) weren't cold.
- **The gateways on the box beat Hetzner's own S3,** with the box about 0.33 ms away.
- **16 requests in parallel were limited by the client** (Python and boto3, one thread each): every server landed
  around 200 PUTs a second, and against a local versitygw the client managed only 290 PUTs and 910 GETs a second.
  One request at a time shows the server's own latency.
- **versitygw doesn't fsync by default:** it acknowledges an object before it's durable unless started with
  `--fsync` (`backend/posix/posix.go`, v1.11.0).
- **rclone syncs nothing on the box:** its SFTP and SMB backends never fsync, so with no cache a PUT returns once the
  box has the object, maybe only in its memory.

## License

[MIT](LICENSE).

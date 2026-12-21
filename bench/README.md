# Block devices and filesystems on a Storage Box

The suite behind the results in the [top-level README](../README.md). Run it on the host, as root, against a Storage
Box of its own: the script mounts that box itself, rebuilds the old chain on it with a throwaway key, and refuses a
live box listed in `LIVE_MOUNTS`. The tools come in a container image ([`Containerfile`](Containerfile)), so nothing
is installed on the host; [`container.sh`](container.sh) runs `bench.sh` in it. Written for Debian 13 (Linux 6.12).

Each case builds its stack, runs fio on its block device and [`fsbench.py`](fsbench.py) on its filesystem, then tears
everything down. For stacks that give a block device, XFS goes on top for the filesystem tests. For ones that only give a
filesystem (`cifs`, `current`, `jfs-*`), the block tests use a loop device on a file in it. `./container.sh list` shows the cases:

| Case | Stack |
|---|---|
| `local` | ceiling: loop on a file on the root filesystem, LUKS2, XFS |
| `cifs` | raw Storage Box over CIFS with the old chain's mount options, no encryption |
| `sftp` | raw Storage Box over SFTP: nbdkit's ssh plugin, NBD, no encryption |
| `current` | the old chain, rebuilt on the bench box: CIFS, ecryptfs, fuse-overlayfs |
| `loop-luks-cifs` | the earlier design: loop on a CIFS file, LUKS2, XFS |
| `loop-luks-cifs-wt` | as `loop-luks-cifs`, on a second CIFS mount with `hard`, which waits out an outage instead of failing, and the image opened `O_DSYNC` by [`loopdsync.py`](loopdsync.py), so the box syncs each write before answering (write-through) |
| `nbdkit` | nbdkit ssh with the retry filter, NBD, LUKS2, XFS |
| `nbdkit-fua` | as `nbdkit`, every write synced on the box (`fuamode=force`) |
| `nbdkit-fua4` | as `nbdkit-fua`, with 4 NBD connections, each its own SSH session |
| `nbdkit-cifs-fua` | as `nbdkit-fua`, but nbdkit's file plugin on a file in the `soft` CIFS mount: the retry filter waits out what CIFS gives up on |
| `nbdkit-cifs-rr` | as `nbdkit-cifs-fua`, with the `retry-request` filter, which retries each failed request without serializing them |
| `nbdkit-cifs-wt` | as `nbdkit-cifs-rr`, the image opened `O_DSYNC` and handed to nbdkit as `fd=3`, so the box stores each write before answering (write-through) |
| `nbdkit-cifs-dio` | as `nbdkit-cifs-wt`, also `O_DIRECT`, without `fuamode=force`: a buffered `O_DSYNC` write waits for the box under the file's lock, so writes go one at a time and each adds an SMB flush; direct I/O does neither |
| `nbdkit-wc` | as `nbdkit-fua`, with a local dm-writecache under LUKS2 |
| `qcow-cifs`, `qcow-ssh` | qcow2 with LUKS encryption via qemu-nbd, on a CIFS file or over qemu's SFTP driver |
| `jfs-sqlite-wb`, `jfs-redis-wb`, `jfs-redis` | JuiceFS 1.4.2 over SFTP, with SQLite or Redis metadata, with or without writeback |
| `s3backer` | s3backer 2.1.6's nbdkit plugin on Hetzner Object Storage, one object per 64 KiB block, LUKS2, XFS |
| `zerofs` | ZeroFS 2.3.7 on Hetzner Object Storage, its own encryption and a local cache, NBD, XFS |

S3 APIs, for a service that keeps its blobs in S3, such as Stalwart (which can encrypt them itself):

| Case | Stack |
|---|---|
| `s3-hetzner` | Hetzner Object Storage itself |
| `s3-rclone` | rclone 1.76.0 `serve s3` on the box over SFTP: one file per object, no cache, so a PUT returns once the box has it |
| `s3-versitygw` | versitygw 1.11.0's posix backend with `--fsync`, on XFS on `nbdkit-cifs-dio`: one file per object, synced before it answers |

Measured:
- **Block** (fio, direct I/O): sequential write and read; 4k random reads and writes at queue depths 32 and 1; and 4k
  writes each followed by a flush.
- **Filesystem**: small files created, created durably, stat'ed and read cold, chown'ed as for `fsGroup`, renamed and
  deleted; a tree of real files extracted, stat'ed and deleted; a 1 GiB file written and read.
- **Discard**, for images on the box or in S3: the space the image takes there after a first `fstrim`, after writing 1 GiB,
  and after deleting it and running `fstrim` again. LUKS is opened with `--allow-discards` in every case. `./container.sh punch` checks the box on
  its own: it punches holes into three files in a row through a fresh CIFS mount and shows the space and the
  sparse attribute after each.
- **S3 API** ([`s3bench.py`](s3bench.py)), with random payloads like encrypted blobs: PUT, GET and HEAD of 4 KiB, 64
  KiB and 1 MiB objects, 16 in parallel and one at a time; a PUT followed by a HEAD, which is how Stalwart writes by
  default (`verifyAfterWrite`); LIST of 2,000 keys; DELETE; one 256 MiB object in parts. The client is Python and
  boto3, which manages about 1,000 requests a second on a fast endpoint; Hetzner allows 750 a second per bucket.
- **Drain**, for the write-back caches (`nbdkit-wc`, `jfs-*-wb`): their speed is local, so it also times how long the
  upload to the box takes afterwards.

Not covered: ZeroFS on the box (it needs an S3 gateway, and one with conditional PUTs or Redis) and JuiceFS on S3 or on
Postgres. Outages have their own test, below.

## Effect on the live system

- Live volumes aren't touched, but the host's network link is shared with them. All cases take a few hours, so run at a quiet time.
- Cold phases drop the host's page cache (`DROP_CACHES=1`), live apps included. Setting 0 avoids that, but cold numbers then mean nothing.
- `WORK` is on the root filesystem. If K3s shares it, the kubelet deletes images and evicts pods below 15% free. A
  run uses up to about `JFS_CACHE_GB` + 2 GiB there and refuses to start if that would leave under 18%.
- Everything goes under `WORK`, including the mounts, and the scratch directory `BOX_DIR` on the bench box. No symlinks or hard
  links are created: the old chain's fuse-overlayfs breaks on them.
- A crashed run can leave devices and mounts behind: `./container.sh cleanup`, and `./container.sh cleanup --remote` to delete the scratch data on the box too.

## Setup

1. The image, built on a workstation with Docker and copied to the host. It pins every tool: Debian 13's packages;
   JuiceFS 1.4.2 and s3backer 2.1.6 built from their tags' commits (Debian's s3backer, 1.5.4, has no NBD); ZeroFS
   2.3.7, rclone 1.76.0 and versitygw 1.11.0 as released, checked against the hashes published with them (ZeroFS
   publishes none, so its hash is the one we downloaded). None is signed in a way checked here.
   ```
   docker build -f bench/Containerfile -t slowbench .
   docker save slowbench:latest | ssh root@HOST k3s ctr -n slowbench images import -
   ```
   That is for a host with K3s; on one with Docker or Podman, `docker save slowbench:latest | ssh root@HOST docker load`.
   The image takes about 1.2 GB on the host. `container.sh` runs it privileged and in the host's network, with `/dev`,
   `WORK`, `bench.conf`, the files it names, and the kernel's modules and journal. A checkout on the host holds
   `container.sh` and `bench.conf`. The kernel needs `nbd`, `dm-crypt`, `xfs`, `cifs`, `9p` and nftables, all in
   Debian's.
2. Access to the bench box. Turn on SSH and Samba support for it in Hetzner's console. For CIFS, put its password in
   `/root/.slowbench-cifs` (`username=USER` and `password=...` lines), then `chmod 600 /root/.slowbench-cifs`. For SSH:
   ```
   ssh-keygen -t ed25519 -N '' -C slowbench -f /root/.ssh/slowbench
   ssh-keyscan -p 23 USER.your-storagebox.de >> /root/.ssh/known_hosts
   ssh-keygen -lf /root/.ssh/known_hosts
   ssh-copy-id -p 23 -s -i /root/.ssh/slowbench.pub USER@USER.your-storagebox.de
   ```
   Compare the fingerprints with the ones Hetzner publishes for Storage Boxes. The host key must be in
   `/root/.ssh/known_hosts`, because qemu's SFTP driver only reads that file. `ssh-copy-id` asks for the box's password.
3. For the S3 cases, a bucket in Hetzner's console, in the location nearest the host (traffic within Hetzner's
   `eu-central` zone, which includes `fsn1`, `nbg1` and `hel1`, is free). Create an S3 credential for it and put it
   in `/root/.slowbench-s3` as one `ACCESS_KEY_ID:SECRET` line, then `chmod 600 /root/.slowbench-s3`. The bench only
   uses `S3_PREFIX` in that bucket and deletes it after each case.
4. Settings: `cp bench.conf.example bench.conf`, fill in the box (and the bucket), then `./container.sh preflight`. It mounts the box, checks
   the tools, that SFTP and CIFS see the same directory, and lists the box's SFTP extensions: flush and FUA in the nbdkit
   cases need `fsync@openssh.com`. It also prints the live chain's mount options, to compare with the ones `bench.sh`
   uses (`CIFS_OPTS`, `setup_current`), if `LIVE_MOUNTS` names them. With a bucket set, it ends with `./container.sh probe`,
   which checks what the bucket supports. ZeroFS needs conditional PUTs, both `If-None-Match` and `If-Match`; if either
   is missing, set `S3_CONDITIONAL_PUT=no` and ZeroFS uses Redis for them.

## Run

```
./container.sh run all
./container.sh run local current jfs-redis-wb
RUN=/var/tmp/slowbench/results/<run> ./container.sh run qcow-ssh
./container.sh report
```

The last one adds a case to an existing run. Results go to `/var/tmp/slowbench/results/<run>/`: one directory per case
with fio's JSON, `fs.jsonl` and `log.txt`, and a summary in `report.md`.

## Outage test

```
./container.sh outage nbdkit-fua 2 20
```

For each length in minutes, it builds the case's stack (`./container.sh outage` lists them) with XFS, and starts
[`outage.py`](outage.py), which writes 50 files of 64 KiB a second. A file counts as acknowledged once it and its
directory are fsynced. For the S3 API cases, `s3bench.py write` PUTs 50 objects of 64 KiB a second instead, and an
object counts once its PUT succeeded; requests that fail are retried every second, as Stalwart retries them. After a minute, an nft rule drops every packet from the bench box (from the S3 endpoint for `s3backer`, `zerofs`
and `s3-hetzner`), so it goes silent as in a real outage; the host's own packets still leave. Then the rule goes, and the test waits up to 30 minutes for writes to
resume, writes for another minute, unmounts, runs `xfs_repair -n`, and checks every acknowledged file. 2 minutes stays
within TCP's retransmission limit (about 15 minutes) and CIFS's 180 s before it declares the box dead; 20 minutes
outlasts both, so the connection has to be rebuilt. `loop-luks-cifs` uses the default `soft`, which fails requests
after that, so expect it to fail the 20-minute test; it's there for comparison. `loop-luks-cifs-wt` uses `hard`,
but failed anyway on 2026-12-02: when CIFS reconnected, one write through the loop device got `EIO` in both tests,
and after 2 minutes it hit XFS's log, which shut the filesystem down. In Linux 6.12, `hard` only makes CIFS wait for the
connection to come back; a write caught in the reconnect can still fail, and only `-EAGAIN` is retried.

`summary.txt` in each result directory says whether writes resumed by themselves and after how long, whether anything
was acknowledged during the outage (it mustn't be), what `xfs_repair` and the check found, the kernel's messages, and CIFS's errors with the box's status codes
and its reconnects, counted by error and then the first few (`trace.txt`, from a trace instance of its own).
The NBD cases run without nbd-client's timeout, so the kernel waits instead of failing requests; expect "Possible stuck
request" and hung-task warnings in the kernel log meanwhile.

```
./container.sh abort nbdkit-fua 5
```

`abort` tests the way out without a reboot: after the given minutes, with the box still blocked, it fails the stuck
I/O on purpose. For the NBD cases that's `kill -9` of the NBD server (nbdkit, or ZeroFS), then `nbd-client -d`, which makes the kernel fail every
outstanding request. `nbd-client -d` alone hangs (seen on 2026-11-30): it sends a disconnect to nbdkit, which reads no
more requests while one is stuck in the retry filter. Then it checks that the writer
and XFS let go and the filesystem unmounts, and after unblocking, that the volume attaches again, XFS mounts and
replays its log, and every acknowledged file is intact. A `hard` CIFS mount has no such way out: `umount -f` in 6.12
only wakes the waiting requests, which go back to waiting. That is accepted: it needs a reboot only if the box doesn't
come back.

Only the bench box's addresses are blocked, and the test refuses if the live box shares one. For the S3 cases it's
the endpoint's addresses, so nothing else on the host should use that location's Object Storage meanwhile. The rule is removed when
the test ends, also on errors, and by `./container.sh cleanup`. Not covered: a box that restarts and loses writes it had
acknowledged but not yet stored; only write-through (`loop-luks-cifs-wt`, `nbdkit-cifs-wt`, `nbdkit-cifs-dio`), where the box stores each write before
answering, protects against that, and only if the box really syncs. `fuamode=force` leaves a gap: it writes, then
flushes, and if the box restarts in between, the flush goes to the reopened file and succeeds.

Remove afterwards: `./container.sh cleanup --remote` (which also deletes `S3_PREFIX` in the bucket), then `/var/tmp/slowbench`, `/root/.ssh/slowbench*`, `/root/.slowbench-cifs`,
`/root/.slowbench-s3`, the box's entry in `known_hosts`, the image (`k3s ctr -n slowbench images rm
docker.io/library/slowbench:latest`, then `k3s ctr namespaces rm slowbench`), the bench box itself, and the bucket and its credential.

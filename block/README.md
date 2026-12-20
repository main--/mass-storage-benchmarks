# Block devices and filesystems on a Storage Box

The suite behind the results in the [top-level README](../README.md). Run it on the host, as root, against a Storage
Box of its own: the script mounts that box itself, rebuilds the old chain on it with a throwaway key, and refuses a
live box listed in `LIVE_MOUNTS`. Written for Debian 13 (Linux 6.12).

Each case builds its stack, runs fio on its block device and [`fsbench.py`](fsbench.py) on its filesystem, then tears
everything down. For stacks that give a block device, XFS goes on top for the filesystem tests. For ones that only give a
filesystem (`cifs`, `current`, `jfs-*`), the block tests use a loop device on a file in it. `./bench.sh list` shows the cases:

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

Measured:
- **Block** (fio, direct I/O): sequential write and read; 4k random reads and writes at queue depths 32 and 1; and 4k
  writes each followed by a flush.
- **Filesystem**: small files created, created durably, stat'ed and read cold, chown'ed as for `fsGroup`, renamed and
  deleted; a tree of real files extracted, stat'ed and deleted; a 1 GiB file written and read.
- **Discard**, for images on the box: the space the image takes there after a first `fstrim`, after writing 1 GiB,
  and after deleting it and running `fstrim` again. LUKS is opened with `--allow-discards` in every case. `./bench.sh punch` checks the box on
  its own: it punches holes into three files in a row through a fresh CIFS mount and shows the space and the
  sparse attribute after each.
- **Drain**, for the write-back caches (`nbdkit-wc`, `jfs-*-wb`): their speed is local, so it also times how long the
  upload to the box takes afterwards.

Not covered: ZeroFS (it needs an S3 gateway and Redis in front of the box) and JuiceFS on the shared Postgres. Outages
have their own test, below.

## Effect on the live system

- Live volumes aren't touched, but the host's network link is shared with them. All cases take a few hours, so run at a quiet time.
- Cold phases drop the host's page cache (`DROP_CACHES=1`), live apps included. Setting 0 avoids that, but cold numbers then mean nothing.
- `WORK` is on the root filesystem. If K3s shares it, the kubelet deletes images and evicts pods below 15% free. A
  run uses up to about `JFS_CACHE_GB` + 2 GiB there and refuses to start if that would leave under 18%.
- Everything goes under `WORK`, including the mounts, and the scratch directory `BOX_DIR` on the bench box. No symlinks or hard
  links are created: the old chain's fuse-overlayfs breaks on them.
- A crashed run can leave devices and mounts behind: `./bench.sh cleanup`, and `./bench.sh cleanup --remote` to delete the scratch data on the box too.

## Setup

1. Packages. Redis only runs while a case needs it, on port 6391:
   ```
   apt install --no-install-recommends fio nbdkit nbd-client libnbd-bin qemu-utils qemu-block-extra cryptsetup-bin xfsprogs redis-server openssl python3 cifs-utils ecryptfs-utils fuse-overlayfs nftables
   systemctl disable --now redis-server
   ```
2. JuiceFS, built from source. Its releases aren't signed, and `checksums.txt` comes from the same place as the
   binary, so it only catches broken downloads. The build pins the tag's commit, and Go checks every dependency against
   `go.sum` and the public checksum database. Build it on the workstation in Docker's `golang` image, statically
   against musl like upstream's release, so it runs whatever the host's libc is.

   On the workstation:
   ```
   git clone --branch v1.4.2 --depth 1 https://github.com/juicedata/juicefs /tmp/juicefs-src
   cd /tmp/juicefs-src && test "$(git rev-parse HEAD)" = 46af7afa9f819b8c9ddafd475fb828d22fe9dd17
   docker run --rm --platform linux/amd64 -v "$PWD":/src -w /src golang:1.25.0-alpine sh -c 'apk add --no-cache gcc musl-dev make git && git config --global --add safe.directory /src && GOFLAGS=-mod=readonly make juicefs STATIC=1 CC=gcc'
   file juicefs && ./juicefs version
   ```
   On the host: `mkdir -p /var/tmp/slowbench/bin`, then on the workstation:
   `scp /tmp/juicefs-src/juicefs root@HOST:/var/tmp/slowbench/bin/`
3. Access to the bench box. Turn on SSH and Samba support for it in Hetzner's console. For CIFS, put its password in
   `/root/.slowbench-cifs` (`username=USER` and `password=...` lines), then `chmod 600 /root/.slowbench-cifs`. For SSH:
   ```
   ssh-keygen -t ed25519 -N '' -C slowbench -f /root/.ssh/slowbench
   ssh-keyscan -p 23 USER.your-storagebox.de >> /root/.ssh/known_hosts
   ssh-keygen -lf /root/.ssh/known_hosts
   ssh-copy-id -p 23 -s -i /root/.ssh/slowbench.pub USER@USER.your-storagebox.de
   ```
   Compare the fingerprints with the ones Hetzner publishes for Storage Boxes. The host key must be in
   `/root/.ssh/known_hosts`, because qemu's SFTP driver only reads that file. `ssh-copy-id` asks for the box's password.
4. Settings: `cp bench.conf.example bench.conf`, fill in the box, then `./bench.sh preflight`. It mounts the box, checks
   the tools, that SFTP and CIFS see the same directory, and lists the box's SFTP extensions: flush and FUA in the nbdkit
   cases need `fsync@openssh.com`. It also prints the live chain's mount options, to compare with the ones `bench.sh`
   uses (`CIFS_OPTS`, `setup_current`), if `LIVE_MOUNTS` names them.

## Run

```
./bench.sh run all
./bench.sh run local current jfs-redis-wb
RUN=/var/tmp/slowbench/results/<run> ./bench.sh run qcow-ssh
./bench.sh report
```

The last one adds a case to an existing run. Results go to `/var/tmp/slowbench/results/<run>/`: one directory per case
with fio's JSON, `fs.jsonl` and `log.txt`, and a summary in `report.md`.

## Outage test

```
./bench.sh outage nbdkit-fua 2 20
```

For each length in minutes, it builds the case's stack (`nbdkit-fua`, `nbdkit-fua4`, `nbdkit-cifs-fua`, `nbdkit-cifs-rr`, `nbdkit-cifs-wt`, `nbdkit-cifs-dio`,
`loop-luks-cifs` or `loop-luks-cifs-wt`) with XFS,
and starts [`outage.py`](outage.py), which writes 50 files of 64 KiB a second. A file counts as acknowledged once it and
its directory are fsynced. After a minute, an nft rule drops every packet from the bench box, so it goes silent as in a
real outage; the host's own packets still leave. Then the rule goes, and the test waits up to 30 minutes for writes to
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
./bench.sh abort nbdkit-fua 5
```

`abort` tests the way out without a reboot: after the given minutes, with the box still blocked, it fails the stuck
I/O on purpose. For the NBD cases that's `kill -9` of nbdkit, then `nbd-client -d`, which makes the kernel fail every
outstanding request. `nbd-client -d` alone hangs (seen on 2026-11-30): it sends a disconnect to nbdkit, which reads no
more requests while one is stuck in the retry filter. Then it checks that the writer
and XFS let go and the filesystem unmounts, and after unblocking, that the volume attaches again, XFS mounts and
replays its log, and every acknowledged file is intact. A `hard` CIFS mount has no such way out: `umount -f` in 6.12
only wakes the waiting requests, which go back to waiting. That is accepted: it needs a reboot only if the box doesn't
come back.

Only the bench box's addresses are blocked, and the test refuses if the live box shares one. The rule is removed when
the test ends, also on errors, and by `./bench.sh cleanup`. Not covered: a box that restarts and loses writes it had
acknowledged but not yet stored; only write-through (`loop-luks-cifs-wt`, `nbdkit-cifs-wt`, `nbdkit-cifs-dio`), where the box stores each write before
answering, protects against that, and only if the box really syncs. `fuamode=force` leaves a gap: it writes, then
flushes, and if the box restarts in between, the flush goes to the reopened file and succeeds.

Remove afterwards: `./bench.sh cleanup --remote`, then `/var/tmp/slowbench`, `/root/.ssh/slowbench*`, `/root/.slowbench-cifs`,
the box's entry in `known_hosts`, the packages, and the bench box itself.

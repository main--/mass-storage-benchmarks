#!/usr/bin/env bash
# Benchmarks encrypted block storage and filesystems on a Hetzner Storage Box. Run on the host as root.
#
#   bench.sh preflight          check settings, tools, SSH access and the box's SFTP extensions
#   bench.sh list               list the cases
#   bench.sh run all|CASE...    run cases into a new results directory (RUN=dir to add to an existing one)
#   bench.sh probe              what the S3 bucket supports (conditional PUT, ranged GET, multipart)
#   bench.sh report [DIR]       summarise a run (default: the latest)
#   bench.sh outage CASE MIN... block the box (or S3) for MIN minutes while a writer writes, then check what survived
#   bench.sh abort CASE MIN...  as outage, but pull the kill switch while still blocked, then attach again
#   bench.sh punch              punch holes into files through a fresh CIFS mount and show whether the box frees the space
#   bench.sh cleanup [--remote] tear down whatever a crashed run left behind; --remote also deletes the scratch data on the box
#
# Each case builds its stack, runs fio on its block device and fsbench.py on its filesystem (or s3bench.py on its S3
# API), then tears it down.
set -Eeuo pipefail
trap 'e=$? l=$LINENO; printf "%s ERROR: %s exited %s (line %s)\n" "$(date +%T)" "$BASH_COMMAND" "$e" "$l" >&2' ERR

HERE=$(cd "$(dirname "$0")" && pwd)
CONF=${CONF:-$HERE/bench.conf}

ALL="local cifs sftp current loop-luks-cifs loop-luks-cifs-wt nbdkit nbdkit-fua nbdkit-fua4 nbdkit-cifs-fua nbdkit-cifs-rr nbdkit-cifs-wt nbdkit-cifs-dio nbdkit-wc qcow-cifs qcow-ssh jfs-sqlite-wb jfs-redis-wb jfs-redis s3backer zerofs s3-hetzner s3-rclone s3-versitygw"
S3_CASES="s3backer zerofs s3-hetzner"  # cases that use Hetzner Object Storage: their outage blocks S3, not the box
declare -A DESC=(
  [local]="ceiling: loop on a file on the root filesystem -> LUKS2 -> XFS"
  [cifs]="raw Storage Box over CIFS with the live mount's options, no encryption; block: loop on a file there"
  [sftp]="raw Storage Box over SFTP: nbdkit ssh -> NBD, no encryption -> XFS"
  [current]="today's chain, rebuilt on the bench box: CIFS -> ecryptfs -> fuse-overlayfs; block: loop on a file there"
  [loop-luks-cifs]="the earlier design: loop on a CIFS file -> LUKS2 -> XFS"
  [loop-luks-cifs-wt]="as loop-luks-cifs, on a separate hard CIFS mount, the image opened O_DSYNC (write-through on the box)"
  [nbdkit]="nbdkit ssh with the retry filter -> NBD -> LUKS2 -> XFS"
  [nbdkit-fua]="as nbdkit, but every write synced on the box (fua filter, fuamode=force)"
  [nbdkit-fua4]="as nbdkit-fua, with 4 NBD connections (4 SSH sessions) instead of NBD_CONNS"
  [nbdkit-cifs-fua]="as nbdkit-fua, but nbdkit's file plugin on a file in the soft CIFS mount instead of SFTP"
  [nbdkit-cifs-rr]="as nbdkit-cifs-fua, with the retry-request filter, which retries a failed request without serializing them"
  [nbdkit-cifs-wt]="as nbdkit-cifs-rr, the image opened O_DSYNC (write-through on the box)"
  [nbdkit-cifs-dio]="as nbdkit-cifs-wt, also O_DIRECT, without fuamode=force"
  [nbdkit-wc]="as nbdkit-fua, with a local dm-writecache between NBD and LUKS2"
  [qcow-cifs]="qcow2 with LUKS encryption on a CIFS file -> qemu-nbd -> XFS"
  [qcow-ssh]="qcow2 with LUKS encryption over qemu's SFTP driver -> qemu-nbd -> XFS"
  [jfs-sqlite-wb]="JuiceFS over SFTP, SQLite metadata, writeback; block: loop on a file there"
  [jfs-redis-wb]="JuiceFS over SFTP, Redis metadata (appendfsync always), writeback; block: loop on a file there"
  [jfs-redis]="JuiceFS over SFTP, Redis metadata, no writeback; block: loop on a file there"
  [s3backer]="s3backer's nbdkit plugin on Hetzner Object Storage, 64 KiB objects -> NBD -> LUKS2 -> XFS"
  [zerofs]="ZeroFS on Hetzner Object Storage (its own encryption) -> NBD -> XFS"
  [s3-hetzner]="S3 API: Hetzner Object Storage itself"
  [s3-rclone]="S3 API: rclone serve s3 on the box over SFTP, objects as files, no cache"
  [s3-versitygw]="S3 API: versitygw's posix backend with --fsync on XFS on nbdkit-cifs-dio"
)

log() { printf '%s %s\n' "$(date +%T)" "$*" >&2; }
warn() { log "WARNING: $*"; }
die() { log "ERROR: $*"; exit 1; }
need() { local t; for t; do command -v "$t" >/dev/null || die "missing tool: $t (see README.md)"; done; }

[[ $EUID -eq 0 ]] || die "run as root"
[[ -f $CONF ]] || die "copy bench.conf.example to $CONF and fill it in"
# shellcheck source=bench.conf.example
source "$CONF"
LIVE_MOUNTS=${LIVE_MOUNTS:-}
: "${BOX_HOST:?} ${BOX_USER:?} ${BOX_PORT:?} ${BOX_KEY:?} ${BOX_KNOWN_HOSTS:?} ${BOX_SHARE:?} ${BOX_CIFS_CREDENTIALS:?}"
: "${BOX_DIR:?} ${BOX_SFTP_PATH:?} ${WORK:?}"
REDIS_PORT=6391
RCLONE_PORT=6392 VERSITYGW_PORT=6393
# Hetzner Object Storage, for the S3 cases; checked when one runs
S3_ENDPOINT=${S3_ENDPOINT:-} S3_REGION=${S3_REGION:-} S3_BUCKET=${S3_BUCKET:-} S3_PREFIX=${S3_PREFIX:-slowbench/}
S3_CREDENTIALS=${S3_CREDENTIALS:-} S3_HOST=${S3_ENDPOINT#*://}; S3_HOST=${S3_HOST%%/*}
BIN=$WORK/bin  # the tools, unless set; the container sets them
JUICEFS=${JUICEFS:-$BIN/juicefs}
ZEROFS=${ZEROFS:-$BIN/zerofs} RCLONE=${RCLONE:-$BIN/rclone} VERSITYGW=${VERSITYGW:-$BIN/versitygw}
S3BACKER_PLUGIN=${S3BACKER_PLUGIN:-$BIN/nbdkit-s3backer-plugin.so}
BOX_MNT=$WORK/mnt/box            # the bench box's share, mounted by this script
CIFS_DIR=$BOX_MNT/$BOX_DIR       # the scratch directory on it

# Guards: the bench never uses the live box, and scratch data only ever goes under WORK.
# The host's mounts, for LIVE_MOUNTS. In the container, container.sh passes a snapshot of the host's table as HOST_MOUNTS.
HOST_MOUNTS=${HOST_MOUNTS:-}
host_findmnt() { findmnt ${HOST_MOUNTS:+-F "$HOST_MOUNTS"} "$@"; }

validate_conf() {
  case $WORK in /var/tmp/?*|/root/?*|/srv/?*) ;; *) die "WORK should be a dedicated directory on the root filesystem";; esac
  case $BOX_DIR in ""|.|..|/*|*/..|../*|*/../*) die "BOX_DIR must be a subdirectory of the share";; esac
  local live
  [[ -z $LIVE_MOUNTS ]] && return 0
  live=$(host_findmnt -rno SOURCE "${LIVE_MOUNTS%% *}" 2>/dev/null || true)
  case ${live,,} in *"//${BOX_HOST,,}/"*) die "BOX_HOST is the live box behind ${LIVE_MOUNTS%% *}; use a separate one";; esac
}
validate_conf

rm_scratch() {
  case $1 in "$WORK"/?*) rm -rf -- "$1";; *) warn "refusing to remove $1";; esac
}

# Cleanup stack: each step registers its undo; they run in reverse when the case exits, failed or not.
CLEANUP=()
on_cleanup() { CLEANUP+=("$(printf '%q ' "$@")"); }
run_cleanup() {
  local i
  for ((i = ${#CLEANUP[@]} - 1; i >= 0; i--)); do
    eval "${CLEANUP[i]}" >>"${OUT:-$WORK}/cleanup.log" 2>&1 || warn "cleanup step failed: ${CLEANUP[i]}"
  done
  CLEANUP=()
}
attached() { echo "$1" >>"$WORK/run/attached"; }  # for `cleanup` after a crash
kill_pid() { kill "$1" 2>/dev/null || return 0; local i; for i in {1..50}; do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; kill -9 "$1"; }
kill_pidfile() { [[ -f $1 ]] && kill_pid "$(cat "$1")"; rm -f "$1"; }
seconds_since() { awk -v a="$1" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }'; }

# The bench box over CIFS, with the options of the production mount this replaces (gid aside). Mounted once per run.
CIFS_OPTS="iocharset=utf8,rw,seal,nobrl,cache=singleclient,file_mode=0660,dir_mode=0775,uid=root,gid=root,actimeo=3600"
box_mount() {
  mountpoint -q "$BOX_MNT" && return 0
  [[ -f $BOX_CIFS_CREDENTIALS ]] || die "missing $BOX_CIFS_CREDENTIALS (see README.md)"
  mkdir -p "$BOX_MNT"
  mount -t cifs "//$BOX_HOST/$BOX_SHARE" "$BOX_MNT" -o "$CIFS_OPTS,credentials=$BOX_CIFS_CREDENTIALS"
  mkdir -p "$CIFS_DIR"
}
box_umount() { mountpoint -q "$BOX_MNT" && { umount "$BOX_MNT" || umount -l "$BOX_MNT"; }; return 0; }
BOX_MNT_HARD=$WORK/mnt/box-hard  # a second mount of the share, with hard, for loop-luks-cifs-wt
umount_if() { mountpoint -q "$1" || return 0; umount "$1"; }

sftp_box() {
  sftp -q -b - -i "$BOX_KEY" -P "$BOX_PORT" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$BOX_KNOWN_HOSTS" "$@" "$BOX_USER@$BOX_HOST"
}

# ---- building blocks; each sets REPLY instead of printing, so its cleanup registers in this shell ----

loop_detach() {  # dev file: only if dev still backs file, since block_on_native detaches its own early
  losetup -n -O BACK-FILE "$1" 2>/dev/null | grep -qxF "$2" || return 0
  losetup -d "$1"
}

mkloop() {
  local dev
  dev=$(losetup --find --show "$1")
  attached "$dev"; on_cleanup loop_detach "$dev" "$1"
  losetup --direct-io=on "$dev" 2>/dev/null || true
  if [[ $(cat "/sys/block/${dev#/dev/}/loop/dio" 2>/dev/null) == 1 ]]; then LOOP_MODE=direct; else LOOP_MODE=buffered; fi
  REPLY=$dev
}

mkloop_dsync() {  # file: loop device with direct I/O on the file opened O_DSYNC (loopdsync.py)
  local dev
  dev=$(python3 -I "$HERE/loopdsync.py" "$1")
  attached "$dev"; on_cleanup loop_detach "$dev" "$1"
  if [[ $(cat "/sys/block/${dev#/dev/}/loop/dio" 2>/dev/null) == 1 ]]; then LOOP_MODE=direct; else LOOP_MODE=buffered; fi
  LOOP_MODE+=", O_DSYNC"
  # the flags column is the open flags in hex; O_DSYNC is 0x1000, O_DIRECT 0x4000
  log "CIFS handle: $(grep -F "${1##*/}" /proc/fs/cifs/open_files 2>/dev/null | head -n 1 || echo 'not listed')"
  REPLY=$dev
}

luks() {  # dev name: format, then open
  [[ $1 != "${NBD_DEV:-}" ]] || NBD_LUKS=1  # so the abort test opens it again
  cryptsetup luksFormat -q --type luks2 --sector-size 4096 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
    --key-file "$WORK/run/key" "$1"
  luks_open "$1" "$2"
}
luks_open() {
  cryptsetup open --allow-discards --key-file "$WORK/run/key" "$1" "slowbench-$2"; on_cleanup luks_close "slowbench-$2"
  REPLY=/dev/mapper/slowbench-$2
}
luks_close() { [[ -e /dev/mapper/$1 ]] || return 0; cryptsetup close "$1"; }

free_nbd() {
  [[ -e /sys/block/nbd0 ]] || modprobe nbd
  local d
  for d in /sys/block/nbd*; do
    [[ -e $d/pid || $(cat "$d/size") != 0 ]] && continue
    REPLY=/dev/${d##*/}; return
  done
  die "no free NBD device"
}

remote_image() {  # sparse image file on the box, created through CIFS
  truncate -s "${IMG_GB}G" "$CIFS_DIR/$1"; on_cleanup rm_scratch "$CIFS_DIR/$1"
  IMAGE_FILE=$CIFS_DIR/$1
}

# nbdkit on IMAGE: its file plugin if IMAGE is an absolute path (a file in the CIFS mount), the plugin and parameters
# in NBD_PLUGIN if IMAGE is -, else its ssh plugin on $BOX_SFTP_PATH/IMAGE. Extra args are filters and their
# parameters; `dsync` opens a file image O_DSYNC, and `direct` O_DSYNC and O_DIRECT.
nbdkit_attach() {
  # for the abort test: what to kill, and how to attach again
  NBD_REATTACH=(nbdkit_attach "$@") NBD_CONNS_USED=$NBD_CONNS NBD_PIDFILE=$WORK/run/$1.nbdkit.pid NBD_WAIT_CIFS=
  local name=$1 image=$2; shift 2
  [[ $image != /* ]] || NBD_WAIT_CIFS=1
  local filters=() params=() a dsync= direct=0
  for a; do
    case $a in --filter=*) filters+=("$a");; dsync) dsync=1;; direct) dsync=1 direct=1;; *) params+=("$a");; esac
  done
  need nbdkit nbd-client
  local sock=$WORK/run/$name.sock
  rm -f "$sock"
  local plugin=(ssh host="$BOX_HOST" port="$BOX_PORT" user="$BOX_USER" path="$BOX_SFTP_PATH/$image"
    identity="$BOX_KEY" known-hosts="$BOX_KNOWN_HOSTS" verify-remote-host=true)
  [[ $image != /* ]] || plugin=(file file="$image")
  [[ $image != - ]] || plugin=("${NBD_PLUGIN[@]}")
  local launch=()
  if [[ -n $dsync ]]; then
    # The file plugin can't open O_DSYNC, but serves an open descriptor (fd=), whose flags its dup() keeps. With
    # O_DSYNC, CIFS opens the file on the box with write-through, also when it reopens it after a reconnect. With
    # O_DIRECT, it also writes past the page cache, without the exclusive inode lock and the extra SMB flush of a
    # buffered O_DSYNC write (Linux 6.12: fs/netfs/buffered_write.c, direct_write.c; fs/smb/client/file.c).
    launch=(python3 -I -c '
import os, sys
flags = os.O_RDWR | os.O_DSYNC | (os.O_DIRECT if sys.argv[2] == "1" else 0)
fd = os.open(sys.argv[1], flags)
if fd != 3:
    os.dup2(fd, 3)
    os.close(fd)
os.set_inheritable(3, True)
os.execvp(sys.argv[3], sys.argv[3:])' "$image" "$direct")
    plugin=(file fd=3)
  fi
  "${launch[@]}" nbdkit -f -U "$sock" "${filters[@]}" "${plugin[@]}" "${params[@]}" 2>>"$OUT/nbdkit.log" &
  local pid=$!
  echo "$pid" >"$WORK/run/$name.nbdkit.pid"; on_cleanup kill_pidfile "$WORK/run/$name.nbdkit.pid"
  local i
  for i in {1..120}; do
    [[ -S $sock ]] && break
    kill -0 "$pid" 2>/dev/null || die "nbdkit exited: $(tail -n 5 "$OUT/nbdkit.log")"
    sleep 0.5
  done
  [[ -S $sock ]] || die "nbdkit did not open its socket"
  # the flags column is the open flags in hex; O_DSYNC is 0x1000, O_DIRECT 0x4000
  [[ -z $dsync ]] || log "CIFS handle: $(grep -F "${image##*/}" /proc/fs/cifs/open_files 2>/dev/null | head -n 1 || echo 'not listed')"
  if command -v nbdinfo >/dev/null; then nbdinfo "nbd+unix:///?socket=$sock" >"$OUT/nbdinfo.txt" 2>&1 || true; fi
  nbd_connect "$name" "$sock"
}

# NBD_TIMEOUT=0 leaves the timeout unset: the kernel then waits for the server however long it takes, instead of
# failing requests. The outage test uses that; the benchmark keeps 600 s so a hung case can't stall the run.
nbd_connect() {  # name socket [nbd-client args]
  local name=$1 sock=$2; shift 2
  free_nbd; local dev=$REPLY
  local timeout=(-t "${NBD_TIMEOUT:-600}")
  [[ ${NBD_TIMEOUT:-600} != 0 ]] || timeout=()
  nbd-client -unix "$sock" "$dev" -b 4096 -C "$NBD_CONNS" "${timeout[@]}" "$@" >/dev/null
  attached "$dev"; on_cleanup nbd_detach "$dev"
  NBD_DEV=$dev NBD_NAME=$name
  REPLY=$dev
}

nbd_detach() { [[ -e /sys/block/${1#/dev/}/pid ]] || return 0; nbd-client -d "$1"; }

RETRY=(--filter=retry retries=1000 retry-delay=5 retry-exponential=no)
# retries each failed request on its own, without reopening, and lets requests run in parallel; 1000 is its maximum
RETRY_REQUEST=(--filter=retry-request retry-request-retries=1000 retry-request-delay=5)

qcow_create() {
  need qemu-img qemu-nbd
  qemu-img create -q --object "secret,id=sec0,file=$WORK/run/key" -f qcow2 \
    -o encrypt.format=luks,encrypt.key-secret=sec0,encrypt.iter-time=100 "$CIFS_DIR/$1" "${IMG_GB}G"
  on_cleanup rm_scratch "$CIFS_DIR/$1"
}

qemu_attach() {  # image options for qemu-nbd --image-opts
  free_nbd; local dev=$REPLY
  qemu-nbd --object "secret,id=sec0,file=$WORK/run/key" --image-opts "$1" -c "$dev" --discard=unmap || return 1
  attached "$dev"; on_cleanup qemu-nbd -d "$dev"
  REPLY=$dev
}

ssh_agent() {
  eval "$(ssh-agent -s)" >/dev/null; on_cleanup kill "$SSH_AGENT_PID"
  ssh-add -q "$BOX_KEY"
}

redis_start() {
  local redis dir=$WORK/run/redis
  redis=$(command -v valkey-server || command -v redis-server) || die "missing tool: redis-server (see README.md)"
  rm -rf "$dir"; mkdir -p "$dir"; on_cleanup rm -rf "$dir"
  "$redis" --port "$REDIS_PORT" --bind 127.0.0.1 --dir "$dir" --appendonly yes --appendfsync always --save '' \
    --daemonize yes --pidfile "$dir/pid" --logfile "$dir/log"
  on_cleanup kill_pidfile "$dir/pid"
  local i
  for i in {1..50}; do [[ -s $dir/pid ]] && break; sleep 0.2; done
  sleep 1
}

jfs_umount() { mountpoint -q "$1" || return 0; "$JUICEFS" umount "$1" || umount -l "$1"; }

jfs_setup() {  # name engine writeback(0|1)
  local name=$1 engine=$2 wb=$3 meta
  need "$JUICEFS" openssl
  export SSH_PRIVATE_KEY_PATH=$BOX_KEY SSH_KNOWN_HOSTS=$BOX_KNOWN_HOSTS
  JFS_RSA_PASSPHRASE=$(head -c 24 /dev/urandom | base64); export JFS_RSA_PASSPHRASE
  openssl genrsa -aes256 -passout env:JFS_RSA_PASSPHRASE -out "$WORK/run/$name.pem" 2048 2>/dev/null
  on_cleanup rm -f "$WORK/run/$name.pem"
  case $engine in
    redis) redis_start; meta=redis://127.0.0.1:$REDIS_PORT/1;;
    sqlite) meta=sqlite3://$WORK/run/$name.db; rm -f "$WORK/run/$name.db"*; on_cleanup rm -f "$WORK/run/$name.db" "$WORK/run/$name.db-wal" "$WORK/run/$name.db-shm";;
  esac
  on_cleanup rm_scratch "$CIFS_DIR/$name"
  "$JUICEFS" format --no-update --storage sftp --bucket "$BOX_HOST:$BOX_PORT:$BOX_SFTP_PATH/$name/" \
    --access-key "$BOX_USER" --encrypt-rsa-key "$WORK/run/$name.pem" --trash-days 0 "$meta" "$name"
  JFS_MNT=$WORK/mnt/$c JFS_CACHE=$WORK/cache/$c
  mkdir -p "$JFS_MNT"; rm -rf "$JFS_CACHE"; on_cleanup rm -rf "$JFS_CACHE"
  local opts=(--cache-dir "$JFS_CACHE" --cache-size "${JFS_CACHE_GB}G" --backup-meta 0 --no-usage-report
    --attr-cache 30 --entry-cache 30 --dir-entry-cache 30 --log "$OUT/juicefs.log")
  [[ $wb == 1 ]] && opts+=(--writeback)
  "$JUICEFS" mount -d "${opts[@]}" "$meta" "$JFS_MNT"; on_cleanup jfs_umount "$JFS_MNT"
  NATIVE_FS=$JFS_MNT/fs NATIVE_BLOCKFILE=$JFS_MNT/block.img
}

jfs_drain() {  # time until everything staged locally has been uploaded
  local staged t0
  staged=$(find "$JFS_CACHE" -path '*rawstaging*' -type f -printf '%s\n' 2>/dev/null | awk '{s += $1} END {print s + 0}')
  t0=$(date +%s.%N)
  "$JUICEFS" umount --flush "$JFS_MNT"
  echo "seconds=$(seconds_since "$t0") bytes=$staged" >"$OUT/drain.txt"
}

# ---- cases: set BLOCKDEV (then XFS on it), or NATIVE_FS and NATIVE_BLOCKFILE (then a loop device on that file) ----

setup_local() {
  need losetup cryptsetup
  truncate -s "${IMG_GB}G" "$WORK/img/local.img"; on_cleanup rm -f "$WORK/img/local.img"
  mkloop "$WORK/img/local.img"; luks "$REPLY" local; BLOCKDEV=$REPLY
}
setup_cifs() { NATIVE_FS=$CIFS_DIR/cifs-fs NATIVE_BLOCKFILE=$CIFS_DIR/cifs-block.img; }

# What fuse-overlayfs needs from the layer below: directories, files, user xattrs and renames.
LAYER_PROBE='
import os, sys
d = sys.argv[1]
os.mkdir(d)
os.setxattr(d, "user.slowbench", b"1"); assert os.getxattr(d, "user.slowbench") == b"1", "dir xattr"
f = os.path.join(d, "f")
with open(f, "wb") as fh: fh.write(b"x" * 5000)
with open(f, "rb") as fh: assert fh.read() == b"x" * 5000, "file content"
os.setxattr(f, "user.slowbench", b"1")
os.mkdir(os.path.join(d, "sub")); os.rename(os.path.join(d, "sub"), os.path.join(d, "sub2"))
os.rename(f, f + "2"); os.unlink(f + "2"); os.rmdir(os.path.join(d, "sub2")); os.rmdir(d)
'
layer_check() {
  local t=$1/.slowbench-probe-$$
  python3 -Ic "$LAYER_PROBE" "$t" || { rm -rf -- "$t"; die "$2: the probe failed in $1 (see the traceback above)"; }
  log "$2: directories, files, user xattrs and renames work"
}

# The chain this replaces (CIFS, ecryptfs, fuse-overlayfs), on the bench box with a throwaway key, with its production
# options and its FUSE writeback tuning; `preflight` prints the live ones (LIVE_MOUNTS) to compare.
setup_current() {
  need ecryptfs-add-passphrase fuse-overlayfs
  local lower=$CIFS_DIR/current-ecrypt crypt=$WORK/mnt/current-crypt ovl=$WORK/mnt/current-ovl sig bdi
  mkdir -p "$lower" "$crypt" "$ovl" "$WORK/mnt/current-empty"; on_cleanup rm_scratch "$lower"
  layer_check "$lower" CIFS
  sig=$(head -c 32 "$WORK/run/key" | ecryptfs-add-passphrase - | sed -n 's/.*sig \[\([0-9a-f]*\)\].*/\1/p')
  [[ -n $sig ]] || die "ecryptfs-add-passphrase gave no signature"
  mount -i -t ecryptfs "$lower" "$crypt" \
    -o "ecryptfs_sig=$sig,ecryptfs_fnek_sig=$sig,ecryptfs_cipher=aes,ecryptfs_key_bytes=16,ecryptfs_unlink_sigs"
  on_cleanup umount "$crypt"
  layer_check "$crypt" ecryptfs
  mkdir -p "$crypt/fovl" "$crypt/fovl-work"
  # As on the live mount: whiteouts as .wh. files. fuse-overlayfs 1.13 otherwise tries mknod, and only falls back
  # on EPERM or ENOTSUP; the Storage Box answers EIO, which fails every mkdir.
  export FUSE_OVERLAYFS_DISABLE_OVL_WHITEOUT=1
  local fovl_opts="lowerdir=$WORK/mnt/current-empty,upperdir=$crypt/fovl,workdir=$crypt/fovl-work,xattr_permissions=2,allow_other,noatime"
  if [[ ${FOVL_DEBUG:-0} == 1 ]]; then  # in the foreground with FUSE's request log, and strace if there is one
    local pre=() i
    command -v strace >/dev/null && pre=(strace -f -tt -o "$OUT/fuse-overlayfs.strace")
    "${pre[@]}" fuse-overlayfs -f -d -o "$fovl_opts" "$ovl" 2>"$OUT/fuse-overlayfs.log" &
    echo $! >"$WORK/run/fovl.pid"; on_cleanup kill_pidfile "$WORK/run/fovl.pid"
    for i in {1..50}; do mountpoint -q "$ovl" && break; sleep 0.2; done
    mountpoint -q "$ovl" || die "fuse-overlayfs did not mount: $(tail -n 5 "$OUT/fuse-overlayfs.log")"
  else
    fuse-overlayfs -o "$fovl_opts" "$ovl"
  fi
  on_cleanup umount "$ovl"
  layer_check "$ovl" fuse-overlayfs
  bdi=$(mountpoint -d "$ovl")
  { echo 0 >"/sys/class/bdi/$bdi/strict_limit" && echo 268435456 >"/sys/class/bdi/$bdi/max_bytes"; } \
    || warn "could not relax FUSE writeback throttling"
  NATIVE_FS=$ovl/fs NATIVE_BLOCKFILE=$ovl/block.img
}
setup_sftp() { remote_image sftp.img; nbdkit_attach sftp sftp.img; BLOCKDEV=$REPLY; }
setup_loop_luks_cifs() {
  need losetup cryptsetup
  remote_image loop-luks.img; mkloop "$CIFS_DIR/loop-luks.img"; luks "$REPLY" loop-luks; BLOCKDEV=$REPLY
}
setup_loop_luks_cifs_wt() {
  need losetup cryptsetup
  remote_image loop-luks-wt.img
  mkdir -p "$BOX_MNT_HARD"
  mount -t cifs "//$BOX_HOST/$BOX_SHARE" "$BOX_MNT_HARD" -o "$CIFS_OPTS,hard,nosharesock,credentials=$BOX_CIFS_CREDENTIALS"
  on_cleanup umount_if "$BOX_MNT_HARD"
  mkloop_dsync "$BOX_MNT_HARD/$BOX_DIR/loop-luks-wt.img"; luks "$REPLY" loop-luks-wt; BLOCKDEV=$REPLY
}
setup_nbdkit() { remote_image nbdkit.img; nbdkit_attach nbdkit nbdkit.img "${RETRY[@]}"; luks "$REPLY" nbdkit; BLOCKDEV=$REPLY; }
setup_nbdkit_fua() {
  remote_image nbdkit-fua.img
  nbdkit_attach nbdkit-fua nbdkit-fua.img --filter=fua "${RETRY[@]}" fuamode=force
  luks "$REPLY" nbdkit-fua; BLOCKDEV=$REPLY
}
setup_nbdkit_fua4() {
  local NBD_CONNS=4
  remote_image nbdkit-fua4.img
  nbdkit_attach nbdkit-fua4 nbdkit-fua4.img --filter=fua "${RETRY[@]}" fuamode=force
  luks "$REPLY" nbdkit-fua4; BLOCKDEV=$REPLY
}
# The default soft CIFS mount fails requests once the box has been gone for about 3 minutes; the retry filter then
# reopens the file until it's back, so the failure reaches nbdkit instead of XFS.
setup_nbdkit_cifs_fua() {
  remote_image nbdkit-cifs-fua.img
  nbdkit_attach nbdkit-cifs-fua "$CIFS_DIR/nbdkit-cifs-fua.img" --filter=fua "${RETRY[@]}" fuamode=force
  luks "$REPLY" nbdkit-cifs-fua; BLOCKDEV=$REPLY
}
# The same without the retry filter, which handles one request at a time. The file's descriptor stays valid across a
# CIFS reconnect (the kernel reopens the handle on the box), so retrying the request alone should be enough.
setup_nbdkit_cifs_rr() {
  remote_image nbdkit-cifs-rr.img
  nbdkit_attach nbdkit-cifs-rr "$CIFS_DIR/nbdkit-cifs-rr.img" --filter=fua "${RETRY_REQUEST[@]}" fuamode=force
  luks "$REPLY" nbdkit-cifs-rr; BLOCKDEV=$REPLY
}
# As nbdkit-cifs-rr, with write-through: the box stores each write before it answers. fuamode=force stays, so each
# write is still followed by an SMB flush. Writes go one at a time (see nbdkit_attach).
setup_nbdkit_cifs_wt() {
  remote_image nbdkit-cifs-wt.img
  nbdkit_attach nbdkit-cifs-wt "$CIFS_DIR/nbdkit-cifs-wt.img" dsync --filter=fua "${RETRY_REQUEST[@]}" fuamode=force
  luks "$REPLY" nbdkit-cifs-wt; BLOCKDEV=$REPLY
}
# As nbdkit-cifs-wt, also O_DIRECT: writes in parallel, one write-through request each and no page cache on the host.
# Without fuamode=force: with write-through it only adds a flush per write; XFS's own flushes still pass.
setup_nbdkit_cifs_dio() {
  remote_image nbdkit-cifs-dio.img
  nbdkit_attach nbdkit-cifs-dio "$CIFS_DIR/nbdkit-cifs-dio.img" direct "${RETRY_REQUEST[@]}"
  luks "$REPLY" nbdkit-cifs-dio; BLOCKDEV=$REPLY
}
setup_nbdkit_wc() {
  need dmsetup
  remote_image nbdkit-wc.img
  nbdkit_attach nbdkit-wc nbdkit-wc.img --filter=fua "${RETRY[@]}" fuamode=force; local origin=$REPLY
  truncate -s "${WC_GB}G" "$WORK/img/wc.img"; on_cleanup rm -f "$WORK/img/wc.img"
  mkloop "$WORK/img/wc.img"; local cache=$REPLY; LOOP_MODE=
  modprobe dm-writecache
  dmsetup create slowbench-wc --table "0 $(blockdev --getsz "$origin") writecache s $origin $cache 4096 0"
  on_cleanup dmsetup remove slowbench-wc
  luks /dev/mapper/slowbench-wc nbdkit-wc; BLOCKDEV=$REPLY
}
post_nbdkit_wc() {  # switch to cleaner mode and time until the cache is empty
  local err total free wb dirty t0
  sync
  read -r _ _ _ err total free wb _ < <(dmsetup status slowbench-wc)
  dirty=$(( (total - free) * 4096 ))
  t0=$(date +%s.%N)
  dmsetup message slowbench-wc 0 cleaner
  while :; do
    read -r _ _ _ err total free wb _ < <(dmsetup status slowbench-wc)
    [[ $free == "$total" && $wb == 0 ]] && break
    if (( ${t0%.*} + DRAIN_TIMEOUT < $(date +%s) )); then warn "writecache did not drain"; break; fi
    sleep 1
  done
  echo "seconds=$(seconds_since "$t0") bytes=$dirty error=$err" >"$OUT/drain.txt"
}
setup_qcow_cifs() {
  qcow_create qcow-cifs.qcow2
  local base="driver=qcow2,encrypt.format=luks,encrypt.key-secret=sec0,file.driver=file,file.filename=$CIFS_DIR/qcow-cifs.qcow2"
  if qemu_attach "$base,cache.direct=on,file.aio=threads"; then QEMU_CACHE=direct
  else qemu_attach "$base"; QEMU_CACHE=writeback; fi
  BLOCKDEV=$REPLY
}
setup_qcow_ssh() {
  qcow_create qcow-ssh.qcow2; ssh_agent
  qemu_attach "driver=qcow2,encrypt.format=luks,encrypt.key-secret=sec0,file.driver=ssh,file.server.host=$BOX_HOST,file.server.port=$BOX_PORT,file.user=$BOX_USER,file.path=$BOX_SFTP_PATH/qcow-ssh.qcow2,file.host-key-check.mode=known_hosts"
  BLOCKDEV=$REPLY
}
setup_jfs_sqlite_wb() { jfs_setup jfs-sqlite-wb sqlite 1; }
setup_jfs_redis_wb() { jfs_setup jfs-redis-wb redis 1; }
setup_jfs_redis() { jfs_setup jfs-redis redis 0; }
post_jfs_sqlite_wb() { jfs_drain; }
post_jfs_redis_wb() { jfs_drain; }

# ---- S3 ----

need_s3() {
  : "${S3_ENDPOINT:?set S3_ENDPOINT in bench.conf} ${S3_REGION:?} ${S3_BUCKET:?} ${S3_CREDENTIALS:?}"
  [[ -f $S3_CREDENTIALS ]] || die "missing $S3_CREDENTIALS (see README.md)"
}
# s3bench.py against the case's S3 API: S3_URL, S3_KEYS, S3_BKT, S3_PFX and S3_REG, set by the case
s3py() {  # S3PY_TIMEOUT: give up after that many seconds
  local pre=(); [[ -n ${S3PY_TIMEOUT:-} ]] && pre=(timeout "$S3PY_TIMEOUT")
  "${pre[@]}" python3 -I "$HERE/s3bench.py" --endpoint "$S3_URL" --region "$S3_REG" --bucket "$S3_BKT" --creds "$S3_KEYS" \
    --prefix "$S3_PFX" "$@"
}
s3_hetzner_env() {  # prefix: s3py on Hetzner Object Storage under S3_PREFIX/prefix, deleted when the case ends
  need_s3
  S3_URL=$S3_ENDPOINT S3_KEYS=$S3_CREDENTIALS S3_BKT=$S3_BUCKET S3_REG=$S3_REGION S3_PFX=$S3_PREFIX$1
  on_cleanup s3py rm
}
s3_alloc() {  # MiB under S3_PFX; ZeroFS reclaims trimmed space in the background, so wait until it settles
  local prev=-1 cur i
  for ((i = 0; i < 12; i++)); do
    sleep 15
    cur=$(s3py du) || cur='?'
    [[ $cur == "$prev" ]] && break
    prev=$cur
  done
  REPLY=$cur
}
gw_keys() {  # random keys for a local gateway
  S3_KEYS=$WORK/run/gw.creds
  printf 'slowbench:%s\n' "$(head -c 24 /dev/urandom | base64 | tr -d '/+=')" >"$S3_KEYS"; chmod 600 "$S3_KEYS"
  on_cleanup rm -f "$S3_KEYS"
}
wait_port() {  # port pid name
  local i
  for i in {1..100}; do
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0
    kill -0 "$2" 2>/dev/null || die "$3 exited, see its log in $OUT"
    sleep 0.2
  done
  die "$3 did not listen on port $1"
}

# s3backer 2.x as an nbdkit plugin, so the kill switch and reattach work as for the other NBD cases. Its own retries
# give up after --maxRetryPause (30 s by default); a day makes it wait out an outage instead. Blocks of 64 KiB, the
# smallest size Hetzner bills; writes are cached for --blockCacheWriteDelay (250 ms) and a flush or FUA writes them out.
setup_s3backer() {
  need nbdkit
  [[ -f $S3BACKER_PLUGIN ]] || die "missing $S3BACKER_PLUGIN (see README.md)"
  s3_hetzner_env s3backer/
  NBD_PLUGIN=("$S3BACKER_PLUGIN" "bucket=$S3_BUCKET" "s3b_prefix=$S3_PFX" "s3b_baseURL=$S3_ENDPOINT/"
    "s3b_region=$S3_REGION" s3b_no-vhost=true "s3b_accessFile=$S3_CREDENTIALS" "s3b_size=${IMG_GB}G"
    s3b_blockSize=64k s3b_listBlocks=true s3b_force=true s3b_maxRetryPause=86400000 s3b_timeout=30)
  nbdkit_attach s3backer -
  echo 64 >"/sys/block/${REPLY#/dev/}/queue/max_sectors_kb" || true  # one request per block, as s3backer suggests
  luks "$REPLY" s3backer; BLOCKDEV=$REPLY USAGE=s3
}

# ZeroFS serves files in .nbd/ on its filesystem as NBD exports; the export is created through its 9P server. ZeroFS
# encrypts, so no LUKS. Telemetry off. If the bucket lacks conditional PUT (`bench.sh probe`), ZeroFS needs Redis.
zerofs_start() {
  local dir=$WORK/run/zerofs
  mkdir -p "$dir" "$WORK/cache/zerofs"
  local cp=
  if [[ ${S3_CONDITIONAL_PUT:-yes} == yes ]]; then
    log "ZeroFS: conditional writes by the object store (S3_CONDITIONAL_PUT=yes)"
  else
    [[ -s $WORK/run/redis/pid ]] || redis_start; cp="conditional_put = \"redis://127.0.0.1:$REDIS_PORT\""
    log "ZeroFS: conditional writes through Redis (S3_CONDITIONAL_PUT=${S3_CONDITIONAL_PUT})"
  fi
  cat >"$dir/zerofs.toml" <<EOF
[cache]
dir = "$WORK/cache/zerofs"
disk_size_gb = $JFS_CACHE_GB.0
memory_size_gb = 1.0

[storage]
url = "s3://$S3_BUCKET/${S3_PFX%/}"
encryption_password = "\${ZEROFS_PASSWORD}"

[aws]
access_key_id = "\${AWS_ACCESS_KEY_ID}"
secret_access_key = "\${AWS_SECRET_ACCESS_KEY}"
region = "$S3_REGION"
endpoint = "$S3_ENDPOINT"
$cp

[servers.ninep]
addresses = ["127.0.0.1:5564"]
unix_socket = "$dir/9p.sock"

[servers.nbd]
addresses = ["127.0.0.1:10809"]
unix_socket = "$dir/nbd.sock"

[telemetry]
enabled = false
EOF
  rm -f "$dir/9p.sock" "$dir/nbd.sock"
  ZEROFS_PASSWORD=$(head -c 32 "$WORK/run/key") AWS_ACCESS_KEY_ID=$(cut -d: -f1 "$S3_CREDENTIALS") \
    AWS_SECRET_ACCESS_KEY=$(cut -d: -f2- "$S3_CREDENTIALS") "$ZEROFS" run -c "$dir/zerofs.toml" >>"$OUT/zerofs.log" 2>&1 &
  echo $! >"$WORK/run/zerofs.pid"; on_cleanup kill_pidfile "$WORK/run/zerofs.pid"
  local i
  for i in {1..150}; do [[ -S $dir/nbd.sock && -S $dir/9p.sock ]] && return 0; kill -0 $! 2>/dev/null || break; sleep 0.2; done
  die "ZeroFS did not start: $(tail -n 5 "$OUT/zerofs.log")"
}
zerofs_attach() {
  zerofs_start
  NBD_REATTACH=(zerofs_attach) NBD_CONNS_USED=$NBD_CONNS NBD_PIDFILE=$WORK/run/zerofs.pid NBD_WAIT_CIFS=
  nbd_connect zerofs "$WORK/run/zerofs/nbd.sock" -N slowbench
}
setup_zerofs() {
  need nbd-client
  [[ -x $ZEROFS ]] || die "missing $ZEROFS (see README.md)"
  s3_hetzner_env zerofs/
  on_cleanup rm -rf "$WORK/cache/zerofs"
  zerofs_start
  local m=$WORK/mnt/zerofs-9p
  mkdir -p "$m"
  mount -t 9p -o trans=unix,version=9p2000.L "$WORK/run/zerofs/9p.sock" "$m"
  mkdir -p "$m/.nbd"; truncate -s "${IMG_GB}G" "$m/.nbd/slowbench"
  umount "$m"
  kill_pidfile "$WORK/run/zerofs.pid"  # zerofs_attach starts it again, as the abort test does
  zerofs_attach; BLOCKDEV=$REPLY USAGE=s3
}

setup_s3_hetzner() { s3_hetzner_env s3-hetzner/; S3_API=1; }

# No cache (--vfs-cache-mode off): a PUT returns once the object is on the box. rclone's SFTP backend doesn't fsync, so
# it may still be only in the box's memory. shell_type=none: no shell commands on the box.
setup_s3_rclone() {
  [[ -x $RCLONE ]] || die "missing $RCLONE (see README.md)"
  gw_keys
  mkdir -p "$CIFS_DIR/s3-rclone"; on_cleanup rm_scratch "$CIFS_DIR/s3-rclone"
  local remote=":sftp,host=$BOX_HOST,port=$BOX_PORT,user=$BOX_USER,key_file=$BOX_KEY,known_hosts_file=$BOX_KNOWN_HOSTS,shell_type=none:$BOX_SFTP_PATH/s3-rclone"
  "$RCLONE" serve s3 "$remote" --addr "127.0.0.1:$RCLONE_PORT" --auth-key "$(tr : , <"$S3_KEYS")" \
    --vfs-cache-mode off --contimeout 10s --timeout 30s --log-file "$OUT/rclone.log" --log-level INFO &
  echo $! >"$WORK/run/rclone.pid"; on_cleanup kill_pidfile "$WORK/run/rclone.pid"
  wait_port "$RCLONE_PORT" $! rclone
  S3_URL=http://127.0.0.1:$RCLONE_PORT S3_BKT=slowbench S3_REG=us-east-1 S3_PFX= S3_CREATE=--create-bucket S3_API=1
}

# versitygw stores each object as a file, metadata in xattrs; --fsync syncs file and directory before it answers.
setup_s3_versitygw() {
  [[ -x $VERSITYGW ]] || die "missing $VERSITYGW (see README.md)"
  setup_nbdkit_cifs_dio
  local m=$WORK/mnt/s3-versitygw
  mkfs.xfs -q -f -K "$BLOCKDEV"
  mkdir -p "$m"; mount -o noatime "$BLOCKDEV" "$m"; on_cleanup umount_if "$m"
  gw_keys
  ROOT_ACCESS_KEY=$(cut -d: -f1 "$S3_KEYS") ROOT_SECRET_KEY=$(cut -d: -f2- "$S3_KEYS") \
    "$VERSITYGW" --port "127.0.0.1:$VERSITYGW_PORT" posix --fsync "$m" >>"$OUT/versitygw.log" 2>&1 &
  echo $! >"$WORK/run/versitygw.pid"; on_cleanup kill_pidfile "$WORK/run/versitygw.pid"
  wait_port "$VERSITYGW_PORT" $! versitygw
  S3_URL=http://127.0.0.1:$VERSITYGW_PORT S3_BKT=slowbench S3_REG=us-east-1 S3_PFX= S3_CREATE=--create-bucket S3_API=1
  BLOCKDEV= IMAGE_FILE=  # the gateway's, not for fio or the discard check
}

s3_tests() {
  log "S3 API tests on $S3_URL"
  S3PY_TIMEOUT=$FS_TIMEOUT s3py ${S3_CREATE:-} bench "$OUT/s3.jsonl" || warn "S3 tests ended early (exit $?)"
}

# ---- tests ----

drop() { [[ $DROP_CACHES == 1 ]] || return 0; sync; echo 3 >/proc/sys/vm/drop_caches; }

fio_job() {
  local name=$1 dev=$2; shift 2
  log "fio $name"
  fio --name="$name" --filename="$dev" --direct=1 --ioengine=libaio --size="$BLOCK_REGION" \
    --output-format=json --output="$OUT/block-$name.json" "$@" || warn "fio $name failed"
}

block_tests() {
  local dev=$1
  fio_job seqwrite "$dev" --rw=write --bs=1M --iodepth=16 --end_fsync=1 --runtime=900
  drop; fio_job seqread "$dev" --rw=read --bs=1M --iodepth=16 --time_based --runtime="$RUNTIME"
  drop; fio_job randread-qd32 "$dev" --rw=randread --bs=4k --iodepth=32 --time_based --runtime="$RUNTIME"
  drop; fio_job randread-qd1 "$dev" --rw=randread --bs=4k --iodepth=1 --time_based --runtime="$RUNTIME"
  fio_job randwrite-qd32 "$dev" --rw=randwrite --bs=4k --iodepth=32 --time_based --runtime="$RUNTIME" --end_fsync=1
  fio_job syncwrite-qd1 "$dev" --rw=randwrite --bs=4k --iodepth=1 --fsync=1 --time_based --runtime="$RUNTIME"
}

fs_tests() {
  log "filesystem tests in $1"
  timeout "$FS_TIMEOUT" python3 -I "$HERE/fsbench.py" --dir "$1" --out "$OUT/fs.jsonl" --files "$FILES" \
    --sync-files "$SYNC_FILES" --file-size "$FILE_SIZE" --tree "$WORK/tree.tar" --big-mb "$BIG_MB" \
    --drop-caches "$DROP_CACHES" || warn "filesystem tests ended early (exit $?)"
}

# Space the image takes on the box, through a fresh mount without attribute caching. The box reports usage a few
# seconds late, so this reads it every 15 s until two readings agree, for up to 3 minutes. ALLOC_ATTR: the
# file's attributes as the box reports them.
image_alloc() {
  local probe=$WORK/mnt/box-probe prev=-1 cur i
  mkdir -p "$probe"
  mount -t cifs "//$BOX_HOST/$BOX_SHARE" "$probe" -o "ro,actimeo=0,credentials=$BOX_CIFS_CREDENTIALS"
  for ((i = 0; i < 12; i++)); do
    sleep 15
    cur=$(( $(stat -c '%b * %B' "$probe/$BOX_DIR/${IMAGE_FILE##*/}") / 1048576 ))
    (( cur == prev )) && break
    prev=$cur
  done
  ALLOC_ATTR=$(dosattr "$probe/$BOX_DIR/${IMAGE_FILE##*/}")
  umount "$probe"
  REPLY=$cur
}

# A CIFS file's DOS attributes; 0x200 is FILE_ATTRIBUTE_SPARSE. Through a mount with attribute caching, the
# client's cached view, which decides whether it asks the box to make the file sparse before punching a hole.
dosattr() {
  python3 -I -c 'import os, sys; print(hex(int.from_bytes(os.getxattr(sys.argv[1], "user.cifs.dosattrib"), "little")))' \
    "$1" 2>/dev/null || echo "?"
}

# Does punching a hole through CIFS free space on the box? Twice the first case of a run freed nothing while later
# ones did, so this uses a fresh mount and several files in a row.
punch_test() {
  local f
  for f in punch-1.img punch-2.img punch-3.img; do
    remote_image "$f"
    dd if=/dev/urandom of="$IMAGE_FILE" bs=1M count=512 conv=notrunc,fsync status=none
    image_alloc; log "$f: $REPLY MiB with 512 MiB written; attributes: client $(dosattr "$IMAGE_FILE"), box $ALLOC_ATTR"
    fallocate -p -o 0 -l 256M "$IMAGE_FILE" || warn "punching failed"
    image_alloc; log "$f: $REPLY MiB after punching 256 MiB; attributes: client $(dosattr "$IMAGE_FILE"), box $ALLOC_ATTR"
  done
}

# fstrim on MNT; TRIM: its output, BUSY: how many free extents XFS skipped because part of them was freed but not yet
# committed (it skips the whole extent, fs/xfs/xfs_discard.c), counted in a trace instance of our own.
trim() {
  local t=/sys/kernel/tracing/instances/slowbench
  # The container has no tracefs of its own; the mount stays in its namespace.
  mountpoint -q /sys/kernel/tracing || mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true
  mkdir -p "$t" 2>/dev/null && echo 1 >"$t/events/xfs/xfs_discard_busy/enable" 2>/dev/null || t=
  TRIM=$(fstrim -v "$1" 2>&1) || warn "fstrim failed: $TRIM"
  BUSY=?; [[ -z $t ]] || { BUSY=$(grep -c xfs_discard_busy "$t/trace" || true); rmdir "$t"; }
}

space() { if [[ $USAGE == s3 ]]; then s3_alloc; else image_alloc; fi; }

discard_check() {  # mnt: does deleting data free space on the box? Trims, writes 1 GiB, deletes it, trims again.
  [[ -n $IMAGE_FILE || $USAGE == s3 ]] || return 0
  local mnt=$1 dmax before full after busy1
  dmax=$(cat "/sys/dev/block/$((0x$(stat -Lc %t "$BLOCKDEV"))):$((0x$(stat -Lc %T "$BLOCKDEV")))/queue/discard_max_bytes")
  log "discard check (discard_max_bytes=$dmax)"
  # fio and the filesystem tests leave freed blocks behind, and mkfs.xfs -K trims nothing: trim first, for a baseline.
  # XFS frees a deleted file's blocks in the background, and fstrim skips them until that's committed: sync first.
  sync; trim "$mnt"; busy1=$BUSY; sync
  space; before=$REPLY
  head -c 1G /dev/urandom >"$mnt/discard.bin"; sync
  space; full=$REPLY
  rm -f "$mnt/discard.bin"
  sync; trim "$mnt"; sync
  space; after=$REPLY
  echo "discard_max_bytes=$dmax before=$before full=$full after=$after busy=$busy1,$BUSY" >"$OUT/discard.txt"
  log "image on the box or in S3: $before MiB trimmed, $full MiB with 1 GiB written, $after MiB after deleting it and fstrim ($TRIM); extents skipped as busy: $busy1, $BUSY"
}

block_on_native() {  # a loop device on a file in the filesystem under test
  truncate -s "$BLOCK_REGION" "$NATIVE_BLOCKFILE"
  mkloop "$NATIVE_BLOCKFILE"; local dev=$REPLY
  echo "block: loop on a file in the filesystem ($LOOP_MODE)" >>"$OUT/stack.txt"
  block_tests "$dev"
  losetup -d "$dev"; rm -f -- "$NATIVE_BLOCKFILE"
}

run_one() {
  c=$1 OUT=$RUN/$1
  mkdir -p "$OUT"
  exec > >(tee -a "$OUT/log.txt") 2>&1
  trap run_cleanup EXIT
  log "case $c: ${DESC[$c]}"
  NATIVE_FS= NATIVE_BLOCKFILE= BLOCKDEV= LOOP_MODE= QEMU_CACHE= IMAGE_FILE= USAGE= S3_URL= S3_CREATE= S3_API=
  "setup_${c//-/_}"
  echo "${DESC[$c]}" >"$OUT/stack.txt"
  [[ -n $LOOP_MODE ]] && echo "loop: $LOOP_MODE" >>"$OUT/stack.txt"
  [[ -n $QEMU_CACHE ]] && echo "qemu cache: $QEMU_CACHE" >>"$OUT/stack.txt"
  if [[ -n $S3_API ]]; then
    s3_tests
  elif [[ -n $NATIVE_FS ]]; then
    mkdir -p "$NATIVE_FS"; on_cleanup rm_scratch "$NATIVE_FS"
    fs_tests "$NATIVE_FS"
    block_on_native
  else
    block_tests "$BLOCKDEV"
    mkfs.xfs -q -f -K "$BLOCKDEV"
    mkdir -p "$WORK/mnt/$c"; mount -o noatime "$BLOCKDEV" "$WORK/mnt/$c"; on_cleanup umount "$WORK/mnt/$c"
    fs_tests "$WORK/mnt/$c"
    discard_check "$WORK/mnt/$c"
  fi
  if declare -F "post_${c//-/_}" >/dev/null; then "post_${c//-/_}"; fi
  log "case $c done"
}

# ---- outage test ----

OUTAGE_CASES="nbdkit-fua nbdkit-fua4 nbdkit-cifs-fua nbdkit-cifs-rr nbdkit-cifs-wt nbdkit-cifs-dio loop-luks-cifs loop-luks-cifs-wt s3backer zerofs s3-hetzner s3-rclone s3-versitygw"
ABORT_CASES="nbdkit-fua nbdkit-fua4 nbdkit-cifs-fua nbdkit-cifs-rr nbdkit-cifs-wt nbdkit-cifs-dio s3backer zerofs"  # a hard CIFS mount has no kill switch
OUTAGE_WARMUP=60       # seconds of writing before the box is blocked
OUTAGE_AFTER=60        # seconds of writing once writes have resumed
OUTAGE_RECOVERY=1800   # seconds to wait for writes to resume after unblocking
NFT_TABLE=slowbench_outage

addrs_of() { getent ahosts "$1" | awk '{print $1}' | sort -u; }

# Only the bench box's addresses get blocked, or the S3 endpoint's for the S3 cases; refuse if the live box shares any.
outage_guard() {  # case
  local host=$BOX_HOST
  [[ " $S3_CASES " != *" $1 "* ]] || { need_s3; host=$S3_HOST; }
  BOX_ADDRS=$(addrs_of "$host")
  [[ -n $BOX_ADDRS ]] || die "can't resolve $host"
  local src live
  src=$(host_findmnt -rno SOURCE "${LIVE_MOUNTS%% *}" 2>/dev/null || true); live=${src#//}; live=${live%%/*}
  if [[ -z $live ]]; then
    warn "no live box mounted (LIVE_MOUNTS), so its addresses can't be checked"
  elif [[ -n $(comm -12 <(echo "$BOX_ADDRS") <(addrs_of "$live")) ]]; then
    die "the bench box shares an address with the live box $live; not blocking it"
  fi
}

# The outage: drop every packet from the box, so it goes silent as in a real one. Our packets still leave.
block_box() {
  local a
  for a in $BOX_ADDRS; do
    if [[ $a == *:* ]]; then nft add rule inet "$NFT_TABLE" inbound ip6 saddr "$a" drop
    else nft add rule inet "$NFT_TABLE" inbound ip saddr "$a" drop; fi
  done
}

acked() { local n; n=$(wc -l 2>/dev/null <"$OUT/acked.txt") || n=0; echo "$n"; }
sample() { echo "$(date +%s) $1 $(acked)" >>"$OUT/timeline.txt"; }
wait_sampling() { local end=$(( $(date +%s) + $1 )); while (( $(date +%s) < end )); do sample "$2"; sleep 5; done; }

xfs_check() {  # dev: read-only check; a dirty log is replayed by mounting first
  local rc=0
  xfs_repair -n "$1" >"$OUT/xfs_repair.txt" 2>&1 || rc=$?
  # A dirty log: with -n, xfs_repair only warns, checks without it and exits 1 on the counters it then finds off
  if (( rc != 0 )) && grep -q 'metadata changes in a log' "$OUT/xfs_repair.txt"; then
    echo "dirty log: replayed it by mounting, then checked again" >>"$OUT/xfs_repair.txt"
    mount -o noatime "$1" "$2" && umount "$2"
    rc=0; xfs_repair -n "$1" >>"$OUT/xfs_repair.txt" 2>&1 || rc=$?
  fi
  REPLY=$rc
}

# Builds the case with XFS (or its S3 API), starts the writer, writes for OUTAGE_WARMUP and blocks the box. Sets MNT,
# WRITER, SINCE, N_BLOCK.
outage_start() {  # case result-name
  c=$1 OUT=$RUN/$2
  mkdir -p "$OUT"
  exec > >(tee -a "$OUT/log.txt") 2>&1
  trap run_cleanup EXIT
  NBD_TIMEOUT=0
  log "$2: ${DESC[$c]}"
  NATIVE_FS= BLOCKDEV= LOOP_MODE= QEMU_CACHE= NBD_DEV= NBD_LUKS= S3_URL= S3_CREATE= S3_API= MNT=
  "setup_${c//-/_}"
  [[ -n $BLOCKDEV || -n $S3_API ]] || die "$c has no block device"
  echo "${DESC[$c]}" >"$OUT/stack.txt"
  if [[ -z $S3_API ]]; then
    MNT=$WORK/mnt/$c
    mkfs.xfs -q -f -K "$BLOCKDEV"
    mkdir -p "$MNT"; mount -o noatime "$BLOCKDEV" "$MNT"; on_cleanup umount_if "$MNT"
    mkdir -p "$MNT/data"
  fi
  nft add table inet "$NFT_TABLE"; on_cleanup nft delete table inet "$NFT_TABLE"
  nft add chain inet "$NFT_TABLE" inbound '{ type filter hook input priority -10; policy accept; }'
  SINCE=$(date '+%Y-%m-%d %H:%M:%S')
  trace_start
  if [[ -n $S3_API ]]; then s3py ${S3_CREATE:-} write "$OUT/acked.txt" "$OUT/events.jsonl" &
  else python3 -I "$HERE/outage.py" write "$MNT/data" "$OUT/acked.txt" "$OUT/events.jsonl" & fi
  WRITER=$!; echo "$WRITER" >"$WORK/run/writer.pid"; on_cleanup kill_pidfile "$WORK/run/writer.pid"
  wait_sampling "$OUTAGE_WARMUP" before
  N_BLOCK=$(acked)
  log "blocking the box ($(echo $BOX_ADDRS)); $N_BLOCK files written so far"
  block_box
}

# Why a request failed: CIFS and netfs errors with the box's status code, and reconnects, in a trace instance of our own
TRACE=/sys/kernel/tracing/instances/slowbench-outage
trace_start() {
  rmdir "$TRACE" 2>/dev/null || true
  mkdir "$TRACE" 2>/dev/null || { warn "no tracefs, so no trace of CIFS errors"; TRACE=; return 0; }
  echo 4096 >"$TRACE/buffer_size_kb"
  local e
  for e in cifs/smb3_reconnect cifs/smb3_cmd_err cifs/smb3_open_err cifs/smb3_write_err netfs/netfs_failure; do
    echo 1 >"$TRACE/events/$e/enable" 2>/dev/null || warn "no trace event $e"
  done
  on_cleanup trace_stop
}
trace_stop() {
  [[ -n $TRACE && -d $TRACE ]] || return 0
  cat "$TRACE/trace" >"$OUT/trace.txt"; rmdir "$TRACE"
}

unblock_box() { nft flush chain inet "$NFT_TABLE" inbound; }
errors() { local n; n=$(grep -c '"event": "error"' "$OUT/events.jsonl" 2>/dev/null) || true; echo "${n:-0}"; }

stop_writer() {  # within $1 seconds; sets STUCK
  kill "$WRITER" 2>/dev/null || true
  local i
  for ((i = 0; i < $1; i++)); do kill -0 "$WRITER" 2>/dev/null || break; sleep 1; done
  STUCK=no
  if kill -0 "$WRITER" 2>/dev/null; then STUCK=yes; warn "the writer did not stop within $1 s: stuck in I/O"; fi
}

check_and_verify() {  # on the unmounted filesystem; sets REPAIR and VERIFY
  xfs_check "$BLOCKDEV" "$MNT"; REPAIR=$REPLY
  mount -o noatime "$BLOCKDEV" "$MNT"
  VERIFY=$(python3 -I "$HERE/outage.py" verify "$MNT/data" "$OUT/acked.txt") || true
  umount "$MNT"  # before the cleanup steps run, which close LUKS before they get to this mount
}

common_summary() {
  trace_stop
  journalctl -k --no-pager -o short-precise --since "$SINCE" >"$OUT/kernel.txt" 2>&1 || true
  local kmsg
  kmsg=$(grep -iE 'xfs|nbd|cifs|i/o error|blk_update|hung_task|blocked for more than|shut ?down' "$OUT/kernel.txt" | head -n 30) || true
  echo "writer errors: $(errors) episodes; $(grep '"event": "stop"' "$OUT/events.jsonl" || echo 'no stop record')"
  echo "xfs_repair -n exit: ${REPAIR:-skipped} (0 = clean)"
  [[ ${REPAIR:-0} == 0 ]] || grep -vE '^ *(- |Phase |No modify flag|        - )' "$OUT/xfs_repair.txt" | head -n 20 | sed 's/^/  /' || true
  echo "verify: ${VERIFY:-not verified}"
  echo "kernel messages (xfs, nbd, cifs, I/O errors, hung tasks; all in kernel.txt):"
  echo "${kmsg:-none}" | sed 's/^/  /'
  [[ -s $OUT/trace.txt ]] || return 0
  # Left out: the live chain's fuse-overlayfs on the live box, and routine answers (name not found, no more files,
  # the second step of a session setup).
  # A reconnect fails every request in flight at once, so count them by event and error before showing the first few.
  local tr
  tr=$(grep -vE '^#|^ *fuse-overlayfs-|status=(0xc0000034|0x80000006|0xc0000016) ' "$OUT/trace.txt") || true
  [[ -n $tr ]] || return 0
  echo "CIFS and netfs errors and reconnects, without routine ones (all in trace.txt):"
  awk '{ ev = ""; err = ""
         for (i = 1; i <= NF; i++) {
           if ($i ~ /^(smb3|netfs)_[a-z_]+:$/) ev = substr($i, 1, length($i) - 1)
           else if ($i ~ /^(e|rc|status)=/) err = err " " $i
         }
         n[ev err]++ }
       END { for (k in n) printf "  %5d  %s\n", n[k], k }' <<<"$tr" | sort -k2
  echo "  first lines:"
  head -n 12 <<<"$tr" | sed 's/^ */    /'
}

# Waits the outage out: does the stack recover by itself, and is everything acknowledged still there?
outage_one() {  # case minutes
  local minutes=$2 n_block10 t_unblock n_unblock resumed= stall
  outage_start "$1" "$1-${minutes}min"
  wait_sampling 10 blocked
  n_block10=$(acked)   # writes in flight when the block started may still complete; later ones mustn't
  wait_sampling $(( minutes * 60 - 10 )) blocked
  n_unblock=$(acked)   # before unblocking, so writes that complete right after it don't count as during the block
  unblock_box
  t_unblock=$(date +%s)
  log "unblocked; $(( n_unblock - N_BLOCK )) files acknowledged while blocked, $(( n_unblock - n_block10 )) of them after the first 10 s"
  while (( $(date +%s) < t_unblock + OUTAGE_RECOVERY )); do
    sample after
    if (( $(acked) > n_unblock )); then resumed=$(( $(date +%s) - t_unblock )); break; fi
    sleep 2
  done
  if [[ -n $resumed ]]; then
    log "writes resumed ${resumed}s after unblocking"
    wait_sampling "$OUTAGE_AFTER" after
  else
    warn "writes did not resume within ${OUTAGE_RECOVERY}s"
  fi
  stop_writer 120
  if [[ -n $S3_API ]]; then
    VERIFY=$(s3py verify "$OUT/acked.txt") || true
  elif [[ $STUCK == no ]] && timeout 300 umount "$MNT"; then check_and_verify
  else warn "could not unmount, so no xfs_repair or verification"; fi
  # longest time between two increases of the acknowledged count, in the 2-5 s resolution of the timeline
  stall=$(awk 'NR == 1 { t = $1; n = $3; next } $3 > n { if ($1 - t > m) m = $1 - t; t = $1; n = $3 } END { print m + 0 }' "$OUT/timeline.txt")
  {
    echo "case: $c ($minutes min blocked)"
    echo "files before blocking: $N_BLOCK"
    echo "acknowledged while blocked: $(( n_unblock - N_BLOCK )) in all, $(( n_unblock - n_block10 )) after the first 10 s (should be 0)"
    echo "writes resumed after unblocking: ${resumed:-no, not within ${OUTAGE_RECOVERY}}s"
    echo "longest stall in acknowledged writes: ${stall}s"
    echo "writer stuck at the end: $STUCK"
    common_summary
  } >"$OUT/summary.txt"
  cat "$OUT/summary.txt"
}

# The way out without a reboot: while the box is still blocked, fail the stuck I/O on purpose. Do the writer and
# XFS let go, and once the box is back, does the volume attach and mount again with everything acknowledged intact?
# After an outage, CIFS answers "Host is down" until it has reconnected. A create reaches the box; a listing may not.
wait_cifs() {
  local i probe=$CIFS_DIR/.slowbench-alive
  for ((i = 0; i < OUTAGE_RECOVERY; i += 5)); do
    if { : >"$probe" && rm -f "$probe"; } 2>/dev/null; then log "CIFS answers again after ${i}s"; return 0; fi
    sleep 5
  done
  warn "CIFS still not answering after ${OUTAGE_RECOVERY}s"; return 1
}

abort_one() {  # case minutes
  local minutes=$2 e0 freed= i unmounted=no reattached=no
  outage_start "$1" "$1-abort-${minutes}min"
  wait_sampling $(( minutes * 60 )) blocked
  e0=$(errors)
  [[ -n $NBD_DEV ]] || die "abort needs an NBD case"
  # nbd-client -d alone hangs: it sends a disconnect to nbdkit, which reads nothing while a request is stuck in the
  # retry filter (one request at a time per connection). Killing nbdkit closes the socket; then -d fails what's left.
  log "kill switch: kill -9 the NBD server, then nbd-client -d $NBD_DEV, with the box still blocked"
  kill -9 "$(cat "$NBD_PIDFILE")" || warn "killing the NBD server failed"
  nbd-client -d "$NBD_DEV" || warn "nbd-client -d failed"
  for ((i = 0; i < 120; i++)); do
    if (( $(errors) > e0 )) || ! kill -0 "$WRITER" 2>/dev/null; then freed=$i; break; fi
    sleep 1
  done
  local let_go="no, still hanging after 120 s"
  [[ -z $freed ]] || let_go="yes, after ${freed}s"
  log "writer let go: $let_go"
  stop_writer 30
  if [[ $STUCK == no ]] && timeout 60 umount "$MNT"; then unmounted=yes; fi
  log "XFS unmounted with the box still blocked: $unmounted"
  unblock_box
  log "unblocked"
  if [[ $unmounted == yes && -n $NBD_DEV ]]; then
    local NBD_CONNS=$NBD_CONNS_USED name=$NBD_NAME
    [[ -z $NBD_LUKS ]] || luks_close "slowbench-$name"
    kill_pidfile "$NBD_PIDFILE"
    [[ -z $NBD_WAIT_CIFS ]] || wait_cifs
    if "${NBD_REATTACH[@]}" && { [[ -z $NBD_LUKS ]] || luks_open "$REPLY" "$name"; }; then
      BLOCKDEV=$REPLY reattached=yes
      check_and_verify
    fi
  elif [[ $unmounted == no ]]; then
    log "waiting for the stack to recover by itself instead"
    stop_writer "$OUTAGE_RECOVERY"
    if [[ $STUCK == no ]] && timeout 300 umount "$MNT"; then check_and_verify; fi
  fi
  {
    echo "case: $c (kill switch after $minutes min blocked, box still blocked)"
    echo "files before blocking: $N_BLOCK"
    echo "writer let go after the kill switch: $let_go"
    echo "XFS unmounted with the box still blocked: $unmounted"
    echo "attached and mounted again after unblocking: $reattached"
    common_summary
  } >"$OUT/summary.txt"
  cat "$OUT/summary.txt"
}

# ---- commands ----

prepare() {
  need fio python3 losetup mkfs.xfs blockdev mount.cifs
  mkdir -p "$WORK"/{run,img,mnt,cache,results,bin}
  # WORK shares the root filesystem with K3s: the kubelet evicts pods and deletes images below 15% free, so keep 18%.
  local size avail peak
  read -r size avail < <(df -B1G --output=size,avail "$WORK" | tail -n 1)
  peak=$(( (JFS_CACHE_GB > WC_GB ? JFS_CACHE_GB : WC_GB) + 2 ))
  (( avail - peak >= size * 18 / 100 )) \
    || die "$WORK has ${avail} GiB free; using about $peak GiB would leave less than 18% of ${size} GiB. Lower JFS_CACHE_GB and WC_GB."
  [[ -s $WORK/run/key ]] || { head -c 48 /dev/urandom | base64 -w0 >"$WORK/run/key"; chmod 600 "$WORK/run/key"; }
  if [[ -z $(tar -tf "$WORK/tree.tar" 2>/dev/null | head -n 1) ]]; then
    (cd "$TREE_SRC" && { find . -type f -size -1024k -print0 || true; } | head -z -n "$TREE_MAX" \
      | tar --null --no-recursion --hard-dereference -T - -cf "$WORK/tree.tar")
  fi
}

preflight() {
  prepare
  box_mount; trap box_umount EXIT
  local marker=.slowbench-marker-$$ t
  echo ok >"$CIFS_DIR/$marker"
  if echo "ls $BOX_SFTP_PATH/$marker" | sftp_box >/dev/null 2>&1; then
    log "OK: SFTP sees CIFS_DIR as $BOX_SFTP_PATH"
  else
    log "FAIL: SFTP can't see $BOX_SFTP_PATH/$marker. Check the key, known_hosts, SSH support on the box, and BOX_SFTP_PATH."
  fi
  rm -f "$CIFS_DIR/$marker"
  log "SFTP home: $(echo pwd | sftp_box 2>/dev/null | sed -n 's/^Remote working directory: //p') (an absolute BOX_SFTP_PATH is safest for qemu)"
  log "SFTP extensions the box offers (nbdkit needs fsync@openssh.com for flush, FUA and multi-conn):"
  echo bye | sftp_box -vvv 2>&1 | grep -o 'Server supports extension.*' | sed 's/^/  /' || log "  (none listed)"
  log "tools:"
  for t in fio python3 losetup cryptsetup mkfs.xfs dmsetup nbdkit nbd-client nbdinfo qemu-img qemu-nbd \
           ssh-agent openssl valkey-server redis-server ecryptfs-add-passphrase fuse-overlayfs "$JUICEFS" \
           "$ZEROFS" "$RCLONE" "$VERSITYGW" "$S3BACKER_PLUGIN"; do
    printf '  %-28s %s\n' "${t##*/}" "$(command -v "$t" || { [[ -f $t ]] && echo "$t"; } || echo missing)" >&2
  done
  if ls /usr/lib/*/qemu/block-ssh.so >/dev/null 2>&1; then log "  qemu ssh driver: found"; else log "  qemu ssh driver: missing (qemu-block-extra)"; fi
  df -h "$WORK" "$BOX_MNT" >&2
  log "live chain, to compare with the options in setup_current and CIFS_OPTS:"
  for t in ${LIVE_MOUNTS:-}; do
    printf '  %s\n' "$(host_findmnt -no TARGET,FSTYPE,OPTIONS --mountpoint "$t" || echo "$t: not mounted")" >&2
  done
  log "tree: $(tar -tf "$WORK/tree.tar" | wc -l) files from $TREE_SRC"
  if [[ -n $S3_BUCKET ]]; then probe; else log "S3_BUCKET not set: no S3 cases"; fi
}

probe() {
  need_s3
  OUT=$WORK; S3_URL=$S3_ENDPOINT S3_KEYS=$S3_CREDENTIALS S3_BKT=$S3_BUCKET S3_REG=$S3_REGION S3_PFX=$S3_PREFIX
  log "S3 bucket $S3_BUCKET at $S3_ENDPOINT:"
  s3py probe >&2
}

env_info() {
  {
    echo "date: $(date -Is)"; echo "kernel: $(uname -r)"; echo "cpus: $(nproc)"; free -g | sed -n 2p
    for t in fio nbdkit qemu-img cryptsetup "$JUICEFS" "$ZEROFS" "$RCLONE" "$VERSITYGW"; do
      command -v "$t" >/dev/null && echo "$("$t" --version 2>&1 | head -n 1)"
    done
    [[ -f $S3BACKER_PLUGIN ]] && echo "s3backer: $(nbdkit --dump-plugin "$S3BACKER_PLUGIN" 2>/dev/null | sed -n 's/^version=//p')"
    echo "settings: IMG_GB=$IMG_GB BLOCK_REGION=$BLOCK_REGION RUNTIME=$RUNTIME FILES=$FILES SYNC_FILES=$SYNC_FILES FILE_SIZE=$FILE_SIZE TREE_MAX=$TREE_MAX BIG_MB=$BIG_MB JFS_CACHE_GB=$JFS_CACHE_GB WC_GB=$WC_GB NBD_CONNS=$NBD_CONNS DROP_CACHES=$DROP_CACHES"
    echo "box addresses: $(getent ahosts "$BOX_HOST" | awk '{print $1}' | sort -u | tr '\n' ' ')"
    { ping -c 5 -q "$BOX_HOST" 2>&1 || true; } | tail -n 2
    if [[ -n $S3_HOST ]]; then
      echo "S3 endpoint addresses: $(getent ahosts "$S3_HOST" | awk '{print $1}' | sort -u | tr '\n' ' ')"
      { ping -c 5 -q "$S3_HOST" 2>&1 || true; } | tail -n 1
    fi
  } >>"$RUN/env.txt"
}

emergency_cleanup() {
  local m d
  nft delete table inet "$NFT_TABLE" 2>/dev/null || true
  for m in $(findmnt -rn -o TARGET | grep "^$WORK/mnt/" | grep -vxF -e "$BOX_MNT" -e "$BOX_MNT_HARD" | sort -r); do
    "$JUICEFS" umount "$m" 2>/dev/null || umount "$m" || umount -l "$m"
  done
  for m in /dev/mapper/slowbench-*; do [[ -e $m ]] && [[ ${m##*/} != slowbench-wc ]] && cryptsetup close "${m##*/}"; done
  [[ -e /dev/mapper/slowbench-wc ]] && dmsetup remove slowbench-wc
  if [[ -f $WORK/run/attached ]]; then
    while read -r d; do
      case $d in
        /dev/nbd*) [[ -e /sys/block/${d#/dev/}/pid ]] && { nbd-client -d "$d" 2>/dev/null || qemu-nbd -d "$d"; };;
        /dev/loop*) losetup "$d" 2>/dev/null | grep -qF "$WORK" && losetup -d "$d";;
      esac
    done <"$WORK/run/attached"
    rm -f "$WORK/run/attached"
  fi
  if [[ ${1:-} == --remote && -n $S3_BUCKET ]]; then
    S3_URL=$S3_ENDPOINT S3_KEYS=$S3_CREDENTIALS S3_BKT=$S3_BUCKET S3_REG=$S3_REGION S3_PFX=$S3_PREFIX
    OUT=$WORK; s3py rm || warn "could not delete $S3_PREFIX in $S3_BUCKET"
  fi
  for m in "$WORK"/run/*.pid "$WORK"/run/redis/pid; do [[ -f $m ]] && kill_pidfile "$m"; done
  umount_if "$BOX_MNT_HARD" || umount -l "$BOX_MNT_HARD"
  rmdir /sys/kernel/tracing/instances/slowbench* 2>/dev/null || true
  if [[ ${1:-} == --remote ]]; then box_mount; rm -rf -- "$CIFS_DIR"; fi
  box_umount
  log "cleaned up"
}

case ${1:-} in
  preflight) preflight;;
  list) for c in $ALL; do printf '%-15s %s\n' "$c" "${DESC[$c]}"; done;;
  run)
    shift; [[ $# -gt 0 ]] || die "name the cases, or all"
    [[ $1 == all ]] && set -- $ALL
    for c; do [[ -n ${DESC[$c]:-} ]] || die "unknown case: $c"; done
    prepare
    box_mount; trap box_umount EXIT
    RUN=${RUN:-$WORK/results/$(date +%Y%m%d-%H%M%S)}; export RUN; mkdir -p "$RUN"
    env_info
    for c; do bash "$0" _case "$c" || warn "case $c failed, see $RUN/$c/log.txt"; done
    python3 -I "$HERE/report.py" "$RUN"
    log "results: $RUN"
    ;;
  _case) run_one "$2";;
  outage|abort)
    cmd=$1; shift; c=${1:-}; shift || true
    cases=$OUTAGE_CASES; [[ $cmd == abort ]] && cases=$ABORT_CASES
    [[ " $cases " == *" $c "* ]] || die "$cmd takes one of: $cases"
    [[ $# -gt 0 ]] || die "give the outage lengths in minutes, e.g. $cmd $c 2 20"
    for m; do [[ $m =~ ^[1-9][0-9]*$ ]] || die "not a number of minutes: $m"; done
    need nft journalctl xfs_repair
    prepare
    box_mount; trap box_umount EXIT
    outage_guard "$c"
    RUN=${RUN:-$WORK/results/outage-$(date +%Y%m%d-%H%M%S)}; export RUN BOX_ADDRS; mkdir -p "$RUN"
    env_info
    for m; do bash "$0" "_$cmd" "$c" "$m" || warn "$cmd $c $m failed, see the log.txt in $RUN"; done
    log "results: $RUN"
    ;;
  _outage) outage_one "$2" "$3";;
  _abort) abort_one "$2" "$3";;
  probe) prepare; probe;;
  punch)
    box_umount; box_mount; trap 'run_cleanup; box_umount' EXIT
    punch_test
    ;;
  report) python3 -I "$HERE/report.py" "${2:-$(ls -td "$WORK"/results/*/ | head -n 1)}";;
  cleanup) emergency_cleanup "${2:-}";;
  *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1;;
esac

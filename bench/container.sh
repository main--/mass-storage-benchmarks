#!/usr/bin/env bash
# Runs bench.sh in the slowbench image (see Containerfile), so nothing is installed on the host. The image has the
# tools and a copy of the scripts; if bench.sh is next to this script, the scripts here are used instead:
#   ./container.sh preflight | run all | report | ...   any bench.sh command
#   ./container.sh shell                                a shell in the same container
# Uses K3s's containerd (`k3s ctr`) if the image is there, else docker or podman. The container is privileged and in the
# host's network: NBD, dm-crypt, the mounts and the nftables rules are the host kernel's. It sees /dev, the kernel's
# modules and journal, WORK, bench.conf, and the files it names (the key, credentials, TREE_SRC). It passes on RUN,
# REPAIR, VERIFY, NBD_TIMEOUT and FOVL_DEBUG.
# shellcheck disable=SC1090
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CONF=${CONF:-$HERE/bench.conf}
IMAGE=${IMAGE:-slowbench:latest}
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
[[ -f $CONF ]] || { echo "copy bench.conf.example to $CONF and fill it in" >&2; exit 1; }

mapfile -t files < <(set +u; source "$CONF"
  printf '%s\n' "$BOX_KEY" "$BOX_KNOWN_HOSTS" "$BOX_CIFS_CREDENTIALS" "$S3_CREDENTIALS" "$TREE_SRC" | grep -v '^$')
WORK=$(set +u; source "$CONF"; echo "$WORK")
[[ $WORK == /?* ]] || { echo "WORK isn't set in $CONF" >&2; exit 1; }
mkdir -p "$WORK/run"
# The container has its own mounts: give it the host's table, so bench.sh can recognise the live box (LIVE_MOUNTS).
cat /proc/self/mountinfo >"$WORK/run/host-mountinfo"

mounts=("/dev:/dev:rw" "/lib/modules:/lib/modules:ro" "$WORK:$WORK:rw")
# The scripts next to this one replace the image's copy, so changing them needs no new image.
[[ -f $HERE/bench.sh ]] && mounts+=("$HERE:/bench:ro")
mounts+=("$CONF:/bench/bench.conf:ro")
for f in /var/log/journal /run/log/journal /etc/machine-id "${files[@]}"; do
  [[ -e $f ]] && mounts+=("$f:$f:ro")
done
if [[ ${1:-} == shell ]]; then set -- bash; else set -- ./bench.sh "$@"; fi
tty=(); [[ -t 0 && -t 1 ]] && tty=(-t)
env=(--env "HOST_MOUNTS=$WORK/run/host-mountinfo"); for v in RUN REPAIR VERIFY NBD_TIMEOUT FOVL_DEBUG; do [[ -v $v ]] && env+=(--env "$v=${!v}"); done

if command -v k3s >/dev/null && k3s ctr -n slowbench images ls -q | grep -qxF "docker.io/library/$IMAGE"; then
  args=(); for m in "${mounts[@]}"; do
    IFS=: read -r src dst mode <<<"$m"
    [[ -d $src ]] && kind=rbind || kind=bind
    args+=(--mount "type=bind,src=$src,dst=$dst,options=$kind:$mode")
  done
  exec k3s ctr -n slowbench run --rm "${tty[@]}" --privileged --net-host "${env[@]}" "${args[@]}" \
    "docker.io/library/$IMAGE" slowbench "$@"
elif rt=$(command -v docker || command -v podman); then
  args=(); for m in "${mounts[@]}"; do args+=(-v "$m"); done
  exec "$rt" run --rm -i "${tty[@]}" --privileged --network host --name slowbench "${env[@]}" "${args[@]}" "$IMAGE" "$@"
else
  echo "$IMAGE isn't in K3s's containerd (namespace slowbench), and there's no docker or podman" >&2; exit 1
fi

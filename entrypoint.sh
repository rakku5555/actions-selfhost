#!/bin/bash
# Runs one fresh VM per job (container side), forever:
#
#   1. get a just-in-time runner config from GitHub (single use: the runner
#      takes exactly one job and is removed from GitHub afterwards)
#   2. boot a new VM from the prepared image with a throw-away disk
#   3. the VM runs the job and powers off
#   4. delete the throw-away disk and start over
#
# Nothing a job writes survives it. /vm only keeps images without secrets:
#   base.qcow2      Debian cloud image (downloaded once, SHA-512 checked)
#   golden.qcow2    prepared image: Docker + runner installed, no registration
#   job.qcow2       the running job's disk (copy-on-write, deleted afterwards)
# The runner config of the job lives only in /tmp (tmpfs).
set -euo pipefail

VM=/vm
RUN=/tmp/run
MONITOR="$RUN/qemu-monitor.sock"
LOG="$RUN/console.log"
GUEST=/usr/local/share/runner-guest
# Fixed on purpose (not configurable): the token is only ever sent here.
readonly API=https://api.github.com

log() { echo "vm: $*"; }
die() { echo "vm: $*" >&2; exit 1; }

# --- settings -------------------------------------------------------------------
RUNNER_URL="${RUNNER_URL:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
RUNNER_LABELS="${RUNNER_LABELS:-vm}"
RUNNER_GROUP="${RUNNER_GROUP:-}"
CPUS="${VM_CPUS:-2}"
MEMORY="${VM_MEMORY:-4G}"
DISK="${VM_DISK:-64G}"
ACCEL="${VM_ACCEL:-kvm}"   # kvm; tcg only for testing without /dev/kvm (very slow)
MAX_HOURS="${RUNNER_MAX_HOURS:-24}"         # a VM is stopped after this (idle or not)
IMAGE_MAX_AGE="${VM_IMAGE_MAX_AGE_DAYS:-7}" # the prepared image is rebuilt (updates)
PIN_RUNNER="${RUNNER_VERSION:-}"            # actions/runner version; empty = latest

[[ "$RUNNER_URL" =~ ^https://github\.com/([A-Za-z0-9_.-]+)(/([A-Za-z0-9_.-]+))?$ ]] \
  || die "RUNNER_URL must be https://github.com/OWNER/REPO or https://github.com/ORG"
owner="${BASH_REMATCH[1]}" repo="${BASH_REMATCH[3]}"
if [ -n "$repo" ]; then
  scope="repos/$owner/$repo"
else
  scope="orgs/$owner"
fi
# Runner / VM name prefix (every job VM gets a unique suffix); by default from
# the repository name, or the organization name (same as setup.sh).
slug="$(printf '%s' "${repo:-$owner}" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-' | cut -c1-32 \
  | sed 's/^[-_]*//; s/[-_]*$//')"
RUNNER_NAME="${RUNNER_NAME:-${slug:-gha}-vm}"
[[ "$GITHUB_TOKEN" =~ ^[A-Za-z0-9_]{20,255}$ ]] \
  || die "GITHUB_TOKEN is missing or invalid (a token that may manage the self-hosted runners)"
[[ "$RUNNER_NAME" =~ ^[A-Za-z0-9_.-]{1,50}$ ]] || die "invalid RUNNER_NAME"
[[ "$RUNNER_LABELS" =~ ^[A-Za-z0-9_.,-]{1,200}$ ]] || die "invalid RUNNER_LABELS"
[[ "$RUNNER_GROUP" =~ ^[A-Za-z0-9_.\ -]{0,64}$ ]] || die "invalid RUNNER_GROUP"
[[ "$CPUS" =~ ^[0-9]{1,3}$ ]] || die "invalid VM_CPUS"
[[ "$MEMORY" =~ ^[0-9]+[MG]$ ]] || die "invalid VM_MEMORY (e.g. 4G)"
[[ "$DISK" =~ ^[0-9]+G$ ]] || die "invalid VM_DISK (e.g. 64G)"
[[ "$MAX_HOURS" =~ ^[1-9][0-9]{0,2}$ ]] || die "invalid RUNNER_MAX_HOURS"
[[ "$IMAGE_MAX_AGE" =~ ^[1-9][0-9]{0,2}$ ]] || die "invalid VM_IMAGE_MAX_AGE_DAYS"
[[ "$PIN_RUNNER" =~ ^([0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})?$ ]] || die "invalid RUNNER_VERSION (e.g. 2.338.2)"

case "$(uname -m)" in
  x86_64)
    img_arch=amd64 arch_label=X64 runner_arch=x64
    # A VGA device stays (-nodefaults removes it): the image's BIOS GRUB
    # does not start the kernel without one. Nothing displays it.
    qemu=(qemu-system-x86_64 -machine "q35,accel=$ACCEL" -vga std)
    ;;
  aarch64)
    img_arch=arm64 arch_label=ARM64 runner_arch=arm64
    qemu=(qemu-system-aarch64 -machine "virt,accel=$ACCEL,gic-version=max"
      -bios /usr/share/qemu-efi-aarch64/QEMU_EFI.fd)
    ;;
  *) die "unsupported host architecture $(uname -m)" ;;
esac
if [ "$ACCEL" = kvm ]; then
  [ -c /dev/kvm ] || die "/dev/kvm is missing: enable virtualization (VT-x / AMD-V, or nested virtualization) on the host"
  [ -r /dev/kvm ] && [ -w /dev/kvm ] || die "/dev/kvm is not accessible from the container"
  qemu+=(-cpu host)
else
  log "WARNING: VM_ACCEL=$ACCEL (software emulation, for testing only)"
  qemu+=(-cpu max)
fi

# QEMU runs unprivileged (Dockerfile USER qemu); its disks, sockets and the
# runner config are readable by this user only.
[ "$(id -u)" != 0 ] || die "must not run as root (the image runs as the qemu user; remove any user: override)"
umask 077
[ -w "$VM" ] || die "$VM is not writable by uid $(id -u); run setup.sh (it fixes the volume's ownership)"
mkdir -p "$RUN"
chmod 700 "$RUN"

# --- GitHub API -----------------------------------------------------------------------
api() { # METHOD PATH [curl args...]
  local method=$1 path=$2
  shift 2
  # HTTPS only, no redirects: the token goes to api.github.com and nowhere else.
  curl -sS --fail-with-body --max-time 60 --proto =https --max-redirs 0 -X "$method" \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    "$API/$path" "$@"
}

runner_group_id() {
  if [ -z "$RUNNER_GROUP" ]; then
    echo 1 # Default
    return
  fi
  [[ "$scope" == orgs/* ]] || die "RUNNER_GROUP only works with an organization RUNNER_URL"
  api GET "$scope/actions/runner-groups?per_page=100" \
    | jq -er --arg n "$RUNNER_GROUP" '[.runner_groups[] | select(.name == $n) | .id][0] // empty'
}
group_id="$(runner_group_id)" || die "runner group \"$RUNNER_GROUP\" not found (or no permission)"

labels_json="$(jq -nc --arg l "self-hosted,Linux,$arch_label,$RUNNER_LABELS" \
  '$l | split(",") | map(select(. != "")) | unique')"

# --- signals: shut the VM down cleanly -----------------------------------------------
stopping=false
qemu_pid=""
powerdown() {
  echo system_powerdown | socat - "UNIX-CONNECT:$MONITOR" >/dev/null 2>&1 \
    || kill "$qemu_pid" 2>/dev/null || true
}
# shellcheck disable=SC2329 # called by the trap below
on_signal() {
  stopping=true
  if [ -n "$qemu_pid" ] && kill -0 "$qemu_pid" 2>/dev/null; then
    log "shutting down the VM"
    powerdown
  fi
}
trap on_signal TERM INT

pause() { sleep "$1" & wait $! || true; } # interruptible by the trap

# The firewall container answers on this abstract socket (scoped to the
# network namespace) once private / LAN ranges are blocked.
egress_filtered() {
  socat -T2 -u ABSTRACT-CONNECT:gha-runner-egress-filter - 2>/dev/null | grep -q ok
}

# Boots a VM and waits until it is off. $1 disk, $2 data ISO, $3 time limit (s)
# The VM is named $vm_name (QEMU process name).
vm_name="$RUNNER_NAME"
run_vm() {
  local deadline=$((SECONDS + $3)) hard="" status=0
  # No VM without the egress filter (firewall container, same namespace).
  until egress_filtered; do
    $stopping && return 1
    log "waiting for the egress filter (firewall container)"
    pause 5
  done
  : > "$LOG"
  # -nodefaults: no default NIC, CD-ROM, parallel port or other unused
  # emulated devices (only the ones listed here).
  # -sandbox: QEMU's seccomp filter; no exec/fork, no privilege changes, no
  # obsolete system calls, no scheduler/CPU-affinity changes.
  "${qemu[@]}" -name "$vm_name" -nodefaults \
    -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
    -smp "$CPUS" -m "$MEMORY" \
    -drive "file=$1,if=virtio,format=qcow2,discard=unmap" \
    -drive "file=$2,if=virtio,format=raw,media=cdrom,readonly=on" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0,mac=52:54:00:12:34:56,romfile= \
    -device virtio-rng-pci \
    -display none -serial "file:$LOG" \
    -monitor "unix:$MONITOR,server,nowait" &
  qemu_pid=$!
  while kill -0 "$qemu_pid" 2>/dev/null; do
    if [ -z "$hard" ] && [ "$SECONDS" -ge "$deadline" ]; then
      log "time limit reached; shutting down the VM"
      powerdown
      hard=$((SECONDS + 180))
    elif [ -n "$hard" ] && [ "$SECONDS" -ge "$hard" ]; then
      kill "$qemu_pid" 2>/dev/null || true
    fi
    pause 2
  done
  wait "$qemu_pid" || status=$?
  qemu_pid=""
  return "$status"
}

# Console of every VM (the file is truncated per VM).
: > "$LOG"
tail -n 0 -F "$LOG" 2>/dev/null &

# --- base image --------------------------------------------------------------------
IMAGE_URL="${VM_IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-${img_arch}.qcow2}"
if [ ! -s "$VM/base.qcow2" ]; then
  log "downloading $IMAGE_URL"
  sums="$(curl -fsSL "${IMAGE_URL%/*}/SHA512SUMS")"
  want="$(awk -v f="${IMAGE_URL##*/}" '$2 == f || $2 == "*" f {print $1}' <<<"$sums")"
  [ -n "$want" ] || die "no SHA-512 for ${IMAGE_URL##*/} in SHA512SUMS"
  curl -fL --retry 3 -o "$VM/base.qcow2.part" "$IMAGE_URL"
  echo "$want  $VM/base.qcow2.part" | sha512sum -c --quiet - || { rm -f "$VM/base.qcow2.part"; die "checksum mismatch"; }
  mv "$VM/base.qcow2.part" "$VM/base.qcow2"
fi
# Left over from an interrupted job, or from the older persistent layout.
rm -f "$VM/job.qcow2" "$VM/golden.new.qcow2" "$VM/disk.qcow2" "$VM/seed.iso" \
  "$VM/registered" "$VM/instance-id" "$VM/console.log"

# --- prepared image (Docker + runner, rebuilt weekly and for new runner releases) ---
# Prints "<version> <sha256>" of the actions/runner release (RUNNER_VERSION, or
# the latest). The SHA-256 of the archive comes from GitHub's asset digest and
# from the release notes; when both are there they must agree. The image build
# verifies the downloaded archive against it and stops on a mismatch.
runner_release() {
  local path=repos/actions/runner/releases/latest json ver asset asset_sha body_sha s
  [ -z "$PIN_RUNNER" ] || path="repos/actions/runner/releases/tags/v$PIN_RUNNER"
  json="$(api GET "$path" 2>/dev/null)" || return 1
  ver="$(jq -er '.tag_name | ltrimstr("v")' <<<"$json")" || return 1
  [[ "$ver" =~ ^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$ ]] || { log "unexpected actions/runner release tag: $ver"; return 1; }
  asset="actions-runner-linux-$runner_arch-$ver.tar.gz"
  asset_sha="$(jq -r --arg n "$asset" \
    'first(.assets[] | select(.name == $n) | .digest // empty | ltrimstr("sha256:")) // empty' <<<"$json")"
  body_sha="$(jq -r --arg a "linux-$runner_arch" \
    '.body // "" | [scan("<!-- BEGIN SHA \($a) -->([0-9a-f]{64})<!-- END SHA \($a) -->")] | .[0][0] // empty' <<<"$json")"
  for s in "$asset_sha" "$body_sha"; do
    [ -z "$s" ] || [[ "$s" =~ ^[0-9a-f]{64}$ ]] || { log "malformed SHA-256 for $asset; not using it"; return 1; }
  done
  if [ -n "$asset_sha" ] && [ -n "$body_sha" ] && [ "$asset_sha" != "$body_sha" ]; then
    log "SHA-256 of $asset differs between the asset digest and the release notes; not using it"
    return 1
  fi
  s="${asset_sha:-$body_sha}"
  [ -n "$s" ] || { log "no SHA-256 for $asset in the release; not using it"; return 1; }
  echo "$ver $s"
}

# The guest scripts the image was built with; a change (e.g. an update of this
# repository) rebuilds the image.
guest_hash="$(cat "$GUEST"/* | sha256sum | cut -c1-16)"

golden_current() { # $1 wanted runner version ("" = unknown, keep the image)
  [ -s "$VM/golden.qcow2" ] && [ -s "$VM/golden.built" ] || return 1
  [ "$(cat "$VM/golden.guest" 2>/dev/null)" = "$guest_hash" ] || return 1
  [ -z "$1" ] || [ "$(cat "$VM/golden.version" 2>/dev/null)" = "$1" ] || return 1
  [ $(( $(date +%s) - $(cat "$VM/golden.built") )) -lt $((IMAGE_MAX_AGE * 86400)) ]
}

build_golden() { # $1 runner version, $2 SHA-256 of its archive
  local dir
  log "preparing the VM image (Debian updates, rootless Docker, actions/runner $1); this takes a few minutes"
  qemu-img create -q -f qcow2 -F qcow2 -b "$VM/base.qcow2" "$VM/golden.new.qcow2" "$DISK"
  dir="$(mktemp -d -p "$RUN")"
  {
    echo "instance-id: image-$(date +%s)"
    echo "local-hostname: runner"
  } > "$dir/meta-data"
  {
    echo "#cloud-config"
    echo "users:"
    echo "  - name: runner"
    echo "    shell: /bin/bash"
    echo "    lock_passwd: true"
    echo "ssh_pwauth: false"
    echo "write_files:"
    for f in runner-setup:/usr/local/sbin/runner-setup:0755 \
             runner-job:/usr/local/sbin/runner-job:0755 \
             actions-runner.service:/etc/systemd/system/actions-runner.service:0644; do
      IFS=: read -r src dst mode <<<"$f"
      echo "  - path: $dst"
      echo "    permissions: '$mode'"
      echo "    encoding: b64"
      echo "    content: $(base64 -w0 "$GUEST/$src")"
    done
    echo "runcmd:"
    echo "  - [sh, -c, '/usr/local/sbin/runner-setup; systemctl poweroff']"
  } > "$dir/user-data"
  {
    echo "RUNNER_VERSION='$1'"
    echo "RUNNER_SHA256='$2'"
  } > "$dir/runner.env"
  genisoimage -quiet -output "$RUN/seed.iso" -volid cidata -joliet -rock \
    "$dir/user-data" "$dir/meta-data" "$dir/runner.env"
  rm -rf "$dir"

  vm_name="$RUNNER_NAME-image"
  run_vm "$VM/golden.new.qcow2" "$RUN/seed.iso" 7200 || true
  rm -f "$RUN/seed.iso"
  if ! $stopping && grep -q 'runner-setup: ready' "$LOG"; then
    mv "$VM/golden.new.qcow2" "$VM/golden.qcow2"
    echo "$1" > "$VM/golden.version"
    echo "$guest_hash" > "$VM/golden.guest"
    date +%s > "$VM/golden.built"
    log "VM image ready"
    return 0
  fi
  rm -f "$VM/golden.new.qcow2"
  return 1
}

# --- one job ------------------------------------------------------------------------------
run_job() {
  local name body resp runner_id dir started
  name="$RUNNER_NAME-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  body="$(jq -nc --arg name "$name" --argjson gid "$group_id" --argjson labels "$labels_json" \
    '{name: $name, runner_group_id: $gid, labels: $labels, work_folder: "_work"}')"
  if ! resp="$(api POST "$scope/actions/runners/generate-jitconfig" -d "$body" 2>&1)"; then
    log "GitHub refused the runner config: $(head -c 300 <<<"$resp")"
    return 1
  fi
  runner_id="$(jq -r .runner.id <<<"$resp")"

  # The config goes to the VM on a small ISO in tmpfs, never to the volume.
  dir="$(mktemp -d -p "$RUN")"
  jq -r .encoded_jit_config <<<"$resp" > "$dir/jitconfig"
  resp=""
  genisoimage -quiet -output "$RUN/job.iso" -volid JOBDATA -joliet -rock "$dir/jitconfig"
  rm -rf "$dir"

  qemu-img create -q -f qcow2 -F qcow2 -b "$VM/golden.qcow2" "$VM/job.qcow2"
  log "runner $name: VM started ($CPUS CPU, $MEMORY memory)"
  started=$SECONDS
  vm_name="$name"
  run_vm "$VM/job.qcow2" "$RUN/job.iso" $((MAX_HOURS * 3600)) || true

  rm -f "$VM/job.qcow2" "$RUN/job.iso"
  # Normally GitHub already removed it after the job; this covers a VM that
  # stopped before taking one.
  api DELETE "$scope/actions/runners/$runner_id" >/dev/null 2>&1 || true
  log "runner $name: VM and disk removed"
  [ $((SECONDS - started)) -ge 90 ]
}

while ! $stopping; do
  release="$(runner_release || true)"
  version="${release%% *}" sha="${release#* }"
  # A pinned version must match even when GitHub cannot be asked.
  if ! golden_current "${version:-$PIN_RUNNER}"; then
    if [ -z "$version" ]; then
      log "cannot look up (or verify) the actions/runner release${PIN_RUNNER:+ $PIN_RUNNER}; retrying in 60 s"
      pause 60
      continue
    fi
    if ! build_golden "$version" "$sha"; then
      $stopping && break
      log "preparing the VM image failed (see the console above); retrying in 10 min"
      pause 600
      continue
    fi
  fi
  $stopping && break
  if ! run_job && ! $stopping; then
    log "the VM stopped early; next try in 60 s"
    pause 60
  fi
done
log "stopped"

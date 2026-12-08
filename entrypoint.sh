#!/bin/bash
# Container side of the runner VMs. Two roles (the first argument):
#
#   build   (the "builder-<arch>" services, one per architecture and host)
#           keep the prepared image of VM_ARCH up to date in /golden: Ubuntu
#           26.04 LTS with its updates, rootless Docker and the latest
#           actions/runner; rebuilt weekly, for new runner releases and when
#           guest/ changes. Only these containers may write /golden.
#   job     (the "vm" service, one per slot; the default) runs one fresh VM
#           per job, forever:
#             1. get a just-in-time runner config from GitHub (single use:
#                the runner takes exactly one job and is removed afterwards)
#             2. boot a new VM from the prepared image with a throw-away disk,
#                encrypted with a key that exists only for this job
#             3. the VM runs the job and powers off
#             4. delete the throw-away disk and its key, and start over
#           /golden is mounted read-only here: a job that broke out of its VM
#           into QEMU still cannot change the image the next jobs start from.
#
# VM_ARCH (x64 or arm64) is the VM's architecture and its only runs-on label
# (ubuntu-x64 / ubuntu-arm64). The host's own architecture runs with KVM; the
# other one is emulated by QEMU (TCG: works on any host, many times slower).
#
# Nothing a job writes survives it. The volumes keep no secrets:
#   /golden/base-ubuntu-26.04-<arch>.qcow2  Ubuntu cloud image (downloaded once,
#                                           SHA-256 checked)
#   /golden/golden-<arch>-<time>.qcow2      prepared images (the current one and
#                                           the one before)
#   /golden/current-<arch>                  file name of the current prepared image
#   /vm/job.qcow2                the running job's disk (copy-on-write, LUKS
#                                encrypted, deleted afterwards)
# The runner config and the disk key of the job live only in /tmp (tmpfs).
set -euo pipefail

ROLE="${1:-job}"
VM=/vm
GOLDEN=/golden
RUN=/tmp/run
MONITOR="$RUN/qemu-monitor.sock"
LOG="$RUN/console.log"
GUEST=/usr/local/share/runner-guest
# Fixed on purpose (not configurable): the token is only ever sent here.
readonly API=https://api.github.com

log() { echo "vm: $*"; }
die() { echo "vm: $*" >&2; exit 1; }

case "$ROLE" in
  job|build) ;;
  *) die "unknown role \"$ROLE\" (job or build)" ;;
esac

# --- settings -------------------------------------------------------------------
RUNNER_URL="${RUNNER_URL:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
ARCH="${VM_ARCH:-x64}"                      # x64 or arm64 (label ubuntu-<arch>)
RUNNER_GROUP="${RUNNER_GROUP:-}"
CPUS="${VM_CPUS:-2}"
MEMORY="${VM_MEMORY:-4G}"
DISK="${VM_DISK:-64G}"
ENCRYPT="${VM_DISK_ENCRYPTION:-1}"          # 1: job disks are LUKS encrypted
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
case "$ARCH" in
  x64) RUNNER_NAME="${RUNNER_NAME:-${slug:-gha}-vm}" ;;
  arm64) RUNNER_NAME="${RUNNER_NAME:-${slug:-gha}-vm-arm64}" ;;
  *) die "invalid VM_ARCH \"$ARCH\" (x64 or arm64)" ;;
esac
# Also the stateless App tokens (ghs_APPID_JWT, about 520 chars with . _ -).
[[ "$GITHUB_TOKEN" =~ ^[A-Za-z0-9_.-]{20,2048}$ ]] \
  || die "GITHUB_TOKEN is missing or invalid (a token that may manage the self-hosted runners)"
[[ "$RUNNER_NAME" =~ ^[A-Za-z0-9_.-]{1,50}$ ]] || die "invalid RUNNER_NAME"
[[ "$RUNNER_GROUP" =~ ^[A-Za-z0-9_.\ -]{0,64}$ ]] || die "invalid RUNNER_GROUP"
[[ "$CPUS" =~ ^[0-9]{1,3}$ ]] || die "invalid VM_CPUS"
[[ "$MEMORY" =~ ^[0-9]+[MG]$ ]] || die "invalid VM_MEMORY (e.g. 4G)"
[[ "$DISK" =~ ^[0-9]+G$ ]] || die "invalid VM_DISK (e.g. 64G)"
[[ "$ENCRYPT" =~ ^[01]$ ]] || die "invalid VM_DISK_ENCRYPTION (1 or 0)"
[[ "$IMAGE_MAX_AGE" =~ ^[1-9][0-9]{0,2}$ ]] || die "invalid VM_IMAGE_MAX_AGE_DAYS"
[[ "$PIN_RUNNER" =~ ^([0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})?$ ]] || die "invalid RUNNER_VERSION (e.g. 2.338.2)"

case "$(uname -m)" in
  x86_64) host_arch=x64 ;;
  aarch64) host_arch=arm64 ;;
  *) die "unsupported host architecture $(uname -m)" ;;
esac
# The host's architecture runs with KVM, the other one is emulated (TCG).
if [ "$ARCH" = "$host_arch" ]; then ACCEL=kvm; else ACCEL=tcg; fi
case "$ARCH" in
  x64)
    img_arch=amd64 runner_arch=x64
    # A VGA device stays (-nodefaults removes it): the image's BIOS GRUB
    # does not start the kernel without one. Nothing displays it.
    qemu=(qemu-system-x86_64 -machine "q35,accel=$ACCEL" -vga std)
    ;;
  arm64)
    img_arch=arm64 runner_arch=arm64
    qemu=(qemu-system-aarch64 -machine "virt,accel=$ACCEL,gic-version=max"
      -bios /usr/share/qemu-efi-aarch64/QEMU_EFI.fd)
    ;;
esac
if [ "$ACCEL" = kvm ]; then
  [ -c /dev/kvm ] || die "/dev/kvm is missing: enable virtualization (VT-x / AMD-V, or nested virtualization) on the host"
  [ -r /dev/kvm ] && [ -w /dev/kvm ] || die "/dev/kvm is not accessible from the container"
  qemu+=(-cpu host)
  accel_note=""
else
  log "VM_ARCH=$ARCH on a $host_arch host: emulated by QEMU (TCG), many times slower than KVM"
  if [ "$ARCH" = arm64 ]; then
    # pauth-impdef: QEMU's own pointer authentication algorithm, much faster
    # to emulate than the architected one (invisible to software).
    qemu+=(-cpu max,pauth-impdef=on)
  else
    qemu+=(-cpu max)
  fi
  accel_note=", emulated"
fi
# A VM is stopped after this many hours (idle or not; KVM and emulated alike);
# 0 = no limit.
MAX_HOURS="${RUNNER_MAX_HOURS:-24}"
[[ "$MAX_HOURS" =~ ^[0-9]{1,3}$ ]] || die "invalid RUNNER_MAX_HOURS (hours, 0 = no limit)"
MAX_HOURS=$((10#$MAX_HOURS))

# QEMU runs unprivileged (Dockerfile USER qemu); its disks, sockets and the
# runner config are readable by this user only.
[ "$(id -u)" != 0 ] || die "must not run as root (the image runs as the qemu user; remove any user: override)"
umask 077
if [ "$ROLE" = build ]; then
  [ -w "$GOLDEN" ] || die "$GOLDEN is not writable by uid $(id -u); run setup.sh (it creates the image volume)"
else
  [ -w "$VM" ] || die "$VM is not writable by uid $(id -u); run setup.sh (it fixes the volume's ownership)"
  [ -r "$GOLDEN" ] && [ -x "$GOLDEN" ] || die "$GOLDEN is not accessible by uid $(id -u); run setup.sh"
  # Read-only for the job VMs, or a VM escape could alter the next jobs' image.
  [ ! -w "$GOLDEN" ] || die "$GOLDEN must be mounted read-only in the vm container (docker-compose.yml: golden:/golden:ro)"
fi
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
if [ "$ROLE" = job ]; then
  group_id="$(runner_group_id)" || die "runner group \"$RUNNER_GROUP\" not found (or no permission)"
  # The only label: workflows use `runs-on: ubuntu-x64` / `runs-on: ubuntu-arm64`.
  labels_json="$(jq -nc --arg l "ubuntu-$ARCH" '[$l]')"
fi

# --- runner registration ---------------------------------------------------------------
runner_id="" # the registered runner of the running job (job role)

# Removes a runner from GitHub. 404 (already gone) counts as done; 422 (still
# running a job) and network errors are retried while $2 tries are left.
delete_runner() { # $1 runner id, $2 tries (default 1)
  local id=$1 tries=${2:-1} code
  while :; do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --proto =https --max-redirs 0 -X DELETE \
      -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "$API/$scope/actions/runners/$id" 2>/dev/null)" || code=000
    case "$code" in 204|404) return 0 ;; esac
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || return 1
    sleep 3
  done
}

# --- signals: docker stop / host shutdown ------------------------------------------------
# The runner registration goes first (the network may be gone soon, e.g. when
# the host shuts down), then the VM gets an ACPI shutdown. run_vm kills it if
# it is not off in time, so the cleanup ends within stop_grace_period.
stopping=false
qemu_pid=""
powerdown() {
  echo system_powerdown | socat - "UNIX-CONNECT:$MONITOR" >/dev/null 2>&1 \
    || kill "$qemu_pid" 2>/dev/null || true
}
# shellcheck disable=SC2329 # called by the trap below
on_signal() {
  $stopping && return
  stopping=true
  log "stop requested"
  # An idle runner is removed right away; a busy one (422) after its VM is off.
  if [ -n "$runner_id" ] && delete_runner "$runner_id"; then
    log "runner registration removed"
    runner_id=""
  fi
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

# Boots a VM and waits until it is off. $1 disk, $2 data ISO, $3 time limit (s,
# 0 = none), $4 key file of an encrypted disk (optional). The VM is named $vm_name (QEMU
# process name).
vm_name="$RUNNER_NAME"
run_vm() {
  local deadline=$((SECONDS + $3)) hard="" status=0
  local drive="file=$1,if=virtio,format=qcow2,discard=unmap" secret=()
  if [ -n "${4:-}" ]; then
    secret=(-object "secret,id=diskkey,file=$4")
    drive+=",encrypt.key-secret=diskkey"
  fi
  # No VM without the egress filter (firewall container, same namespace).
  until egress_filtered; do
    $stopping && return 1
    log "waiting for the egress filter (firewall container)"
    pause 5
  done
  $stopping && return 1 # no new VM once a stop was requested
  : > "$LOG"
  # -nodefaults: no default NIC, CD-ROM, parallel port or other unused
  # emulated devices (only the ones listed here).
  # -sandbox: QEMU's seccomp filter; no exec/fork, no privilege changes, no
  # obsolete system calls, no scheduler/CPU-affinity changes.
  "${qemu[@]}" -name "$vm_name" -nodefaults \
    -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
    -smp "$CPUS" -m "$MEMORY" \
    "${secret[@]}" \
    -drive "$drive" \
    -drive "file=$2,if=virtio,format=raw,media=cdrom,readonly=on" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0,mac=52:54:00:12:34:56,romfile= \
    -device virtio-rng-pci \
    -display none -serial "file:$LOG" \
    -monitor "unix:$MONITOR,server,nowait" &
  qemu_pid=$!
  while kill -0 "$qemu_pid" 2>/dev/null; do
    if [ -z "$hard" ] && $stopping; then
      # Stop requested (also when the signal came just before qemu_pid was
      # set): 100 s for the ACPI shutdown, leaving time within the 3 min
      # stop_grace_period to remove the disk and the runner registration.
      powerdown
      hard=$((SECONDS + 100))
    elif [ -z "$hard" ] && [ "$3" -gt 0 ] && [ "$SECONDS" -ge "$deadline" ]; then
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

# --- prepared image (shared, read-only for the job VMs) ------------------------------
# The guest scripts the image was built with; a change (e.g. an update of this
# repository) rebuilds the image.
guest_hash="$(cat "$GUEST"/* | sha256sum | cut -c1-16)"

BASE="$GOLDEN/base-ubuntu-26.04-$img_arch.qcow2"
POINTER="$GOLDEN/current-$ARCH"

current_golden() { # prints the path of the current prepared image of $ARCH
  local f
  f="$(cat "$POINTER" 2>/dev/null)" || return 1
  [[ "$f" =~ ^golden-$ARCH-[0-9]{1,12}\.qcow2$ ]] || return 1
  [ -s "$GOLDEN/$f" ] && [ -s "$GOLDEN/${f%.qcow2}.info" ] || return 1
  echo "$GOLDEN/$f"
}
golden_info() { # $1 image path, $2 key (version, guest, built)
  sed -n "s/^$2=//p" "${1%.qcow2}.info" 2>/dev/null | head -n1
}
golden_age_days() { # $1 image path
  local built
  built="$(golden_info "$1" built)"
  [[ "$built" =~ ^[0-9]{1,12}$ ]] || { echo 99999; return; }
  echo $(( ($(date +%s) - built) / 86400 ))
}

# ==== role: build ======================================================================
if [ "$ROLE" = build ]; then
  # --- base image: Ubuntu 26.04 LTS cloud image (its latest build; the image
  # build installs all updates and requires 26.04.1 or later) ---
  IMAGE_URL="https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-${img_arch}.img"
  # Left over from an interrupted build of this architecture, and the Debian
  # images of older versions (not used any more).
  rm -f "$GOLDEN/golden-$ARCH-"*.part "$BASE.part" "$POINTER.new"
  rm -f "$GOLDEN/base.qcow2" "$GOLDEN/current" "$GOLDEN"/golden-[0-9]*.qcow2 "$GOLDEN"/golden-[0-9]*.info
  if [ ! -s "$BASE" ]; then
    log "downloading $IMAGE_URL"
    sums="$(curl -fsSL --proto =https "${IMAGE_URL%/*}/SHA256SUMS")"
    want="$(awk -v f="${IMAGE_URL##*/}" '$2 == f || $2 == "*" f {print $1}' <<<"$sums")"
    [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "no SHA-256 for ${IMAGE_URL##*/} in SHA256SUMS"
    curl -fL --proto =https --retry 3 -o "$BASE.part" "$IMAGE_URL"
    echo "$want  $BASE.part" | sha256sum -c --quiet - || { rm -f "$BASE.part"; die "checksum mismatch"; }
    mv "$BASE.part" "$BASE"
  fi

  # Prints "<version> <sha256>" of the actions/runner release (RUNNER_VERSION,
  # or the latest). The SHA-256 of the archive comes from GitHub's asset digest
  # and from the release notes; when both are there they must agree. The image
  # build verifies the downloaded archive against it and stops on a mismatch.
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

  golden_current() { # $1 wanted runner version ("" = unknown, keep the image)
    local g
    g="$(current_golden)" || return 1
    [ "$(golden_info "$g" guest)" = "$guest_hash" ] || return 1
    [ -z "$1" ] || [ "$(golden_info "$g" version)" = "$1" ] || return 1
    [ "$(golden_age_days "$g")" -lt "$IMAGE_MAX_AGE" ]
  }

  build_golden() { # $1 runner version, $2 SHA-256 of its archive
    local dir name prev f limit os
    name="golden-$ARCH-$(date +%s).qcow2"
    if [ "$ACCEL" = kvm ]; then
      log "preparing the $ARCH VM image (Ubuntu 26.04 updates, rootless Docker, actions/runner $1); this takes a few minutes"
    else
      log "preparing the $ARCH VM image (Ubuntu 26.04 updates, rootless Docker, actions/runner $1); emulated: this can take hours"
    fi
    # The backing file is referenced by its /golden path: the vm containers
    # mount the volume at the same path.
    qemu-img create -q -f qcow2 -F qcow2 -b "$BASE" "$GOLDEN/$name.part" "$DISK" \
      || { log "could not create $GOLDEN/$name.part"; return 1; }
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
    # 2 hours with KVM; no limit when emulated (slow, but it gets there).
    if [ "$ACCEL" = kvm ]; then limit=7200; else limit=0; fi
    run_vm "$GOLDEN/$name.part" "$RUN/seed.iso" "$limit" || true
    rm -f "$RUN/seed.iso"
    if $stopping || ! grep -q 'runner-setup: ready' "$LOG"; then
      rm -f "$GOLDEN/$name.part"
      return 1
    fi
    # New file, then the pointer (atomic rename): a job VM that is starting or
    # running keeps the image it opened.
    os="$(sed -n 's/.*runner-setup: os: //p' "$LOG" | tail -n1 | tr -d '\r' | tr -c 'A-Za-z0-9 ().,_-' ' ' | head -c 80)"
    printf 'version=%s\nguest=%s\nbuilt=%s\nos=%s\n' "$1" "$guest_hash" "$(date +%s)" "$os" \
      > "$GOLDEN/${name%.qcow2}.info"
    mv "$GOLDEN/$name.part" "$GOLDEN/$name"
    prev="$(cat "$POINTER" 2>/dev/null || true)"
    echo "$name" > "$POINTER.new"
    mv -f "$POINTER.new" "$POINTER"
    # Older images go; the previous one stays for a VM that read the pointer
    # just before the switch (running VMs keep theirs open, also when deleted).
    for f in "$GOLDEN/golden-$ARCH-"*.qcow2; do
      [ -e "$f" ] || continue
      case "${f##*/}" in "$name"|"$prev") continue ;; esac
      rm -f "$f" "${f%.qcow2}.info"
    done
    log "$ARCH VM image ready ($name: $os)"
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
    pause 900 # checked every 15 minutes
  done
  log "stopped"
  exit 0
fi

# ==== role: job =========================================================================
# /vm holds only the running job's disk: anything else (an interrupted job, the
# per-slot images of older versions, files a VM escape could have left) goes.
clean_vm_dir() { find "$VM" -mindepth 1 -delete 2>/dev/null || true; }
clean_vm_dir

# Registrations this slot left behind when it could not remove them (killed,
# power loss, no network while the host shut down): offline runners named
# "$RUNNER_NAME-<6 hex>" (only this slot's names; other slots add "-2", ...).
remove_stale_runners() {
  local page=1 json id
  while :; do
    json="$(api GET "$scope/actions/runners?per_page=100&page=$page" 2>/dev/null)" || return 0
    while read -r id; do
      [ -n "$id" ] || continue
      delete_runner "$id" && log "removed the stale runner registration $id"
    done < <(jq -r --arg p "$RUNNER_NAME-" '.runners[]
        | select(.status == "offline" and (.name | startswith($p))
                 and (.name | ltrimstr($p) | test("^[0-9a-f]{6}$")))
        | .id' <<<"$json")
    [ "$(jq '.runners | length' <<<"$json")" -eq 100 ] || return 0
    page=$((page + 1))
  done
}
remove_stale_runners

run_job() { # $1 prepared image
  local name body resp dir started key=""
  name="$RUNNER_NAME-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  body="$(jq -nc --arg name "$name" --argjson gid "$group_id" --argjson labels "$labels_json" \
    '{name: $name, runner_group_id: $gid, labels: $labels, work_folder: "_work"}')"
  if ! resp="$(api POST "$scope/actions/runners/generate-jitconfig" -d "$body" 2>&1)"; then
    log "GitHub refused the runner config: $(head -c 300 <<<"$resp")"
    return 1
  fi
  runner_id="$(jq -r .runner.id <<<"$resp")"
  [[ "$runner_id" =~ ^[0-9]{1,15}$ ]] || { log "unexpected runner id from GitHub"; runner_id=""; return 1; }

  # The config goes to the VM on a small ISO in tmpfs, never to the volume.
  dir="$(mktemp -d -p "$RUN")"
  jq -r .encoded_jit_config <<<"$resp" > "$dir/jitconfig"
  resp=""
  genisoimage -quiet -output "$RUN/job.iso" -volid JOBDATA -joliet -rock "$dir/jitconfig"
  rm -rf "$dir"

  clean_vm_dir
  if [ "$ENCRYPT" = 1 ]; then
    # Random 256-bit key for this job only, in tmpfs; it is deleted with the
    # disk, so what the job wrote cannot be read back from the host's storage
    # (also not from blocks the deletion leaves on the drive). The key is
    # random, so the LUKS key derivation needs no stretching (iter-time in ms).
    key="$RUN/job.key"
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$key"
    qemu-img create -q --object "secret,id=diskkey,file=$key" -f qcow2 \
      -o "encrypt.format=luks,encrypt.key-secret=diskkey,encrypt.iter-time=10" \
      -b "$1" -F qcow2 "$VM/job.qcow2" || key="" # failure: see below
  else
    qemu-img create -q -f qcow2 -F qcow2 -b "$1" "$VM/job.qcow2" || true
  fi
  if [ ! -s "$VM/job.qcow2" ] || { [ "$ENCRYPT" = 1 ] && [ -z "$key" ]; }; then
    log "could not create the job disk"
    rm -f "$VM/job.qcow2" "$RUN/job.iso" "$RUN/job.key"
    delete_runner "$runner_id" 3 || true
    runner_id=""
    return 1
  fi
  log "runner $name (runs-on: ubuntu-$ARCH): VM started ($CPUS CPU, $MEMORY memory${key:+, encrypted disk}$accel_note)"
  started=$SECONDS
  vm_name="$name"
  run_vm "$VM/job.qcow2" "$RUN/job.iso" $((MAX_HOURS * 3600)) "$key" || true

  rm -f "$VM/job.qcow2" "$RUN/job.iso" "$RUN/job.key"
  # Normally GitHub already removed it after the job; this covers a VM that
  # stopped before taking one, and a stop (docker stop / host shutdown). A
  # cancelled job can keep it "busy" for a few seconds, hence the retries.
  if [ -n "$runner_id" ] && ! delete_runner "$runner_id" 4; then
    log "runner $name: could not remove the registration (removed at the next start)"
  fi
  runner_id=""
  log "runner $name: VM and disk removed"
  [ $((SECONDS - started)) -ge 90 ]
}

waited=0
while ! $stopping; do
  if ! golden="$(current_golden)"; then
    [ $((waited % 600)) -ne 0 ] || log "waiting for the prepared $ARCH VM image (built by the builder-$ARCH container)"
    waited=$((waited + 5))
    pause 5
    continue
  fi
  waited=0
  age="$(golden_age_days "$golden")"
  [ "$age" -lt $((IMAGE_MAX_AGE * 2)) ] \
    || log "WARNING: the prepared VM image is $age days old; is the builder-$ARCH container running?"
  if ! run_job "$golden" && ! $stopping; then
    log "the VM stopped early; next try in 60 s"
    pause 60
  fi
done
log "stopped"

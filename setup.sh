#!/usr/bin/env bash
# Sets up and starts the runner VMs (run on the runner host):
#
#   bash setup.sh                                  # settings from .env
#   bash setup.sh https://github.com/OWNER/REPO    # or an organization URL
#   bash setup.sh --x64 3 --arm64 1                # VMs per architecture
#
# Every job gets a fresh Ubuntu 26.04 LTS VM that is deleted afterwards
# (one-time runners). Workflows choose the architecture by its label:
# `runs-on: ubuntu-x64` or `runs-on: ubuntu-arm64`. The host's architecture
# runs with KVM, the other one is emulated by QEMU (slow).
# --x64 N / --arm64 N: VMs (= parallel jobs) per architecture, 0 for none
# (--count is --x64). Default: as many as exist, at least 1 of each.
# Everything is one Compose project named after the repository (or the
# organization) of RUNNER_URL, <repo>-runner: setup.sh writes its services
# into docker-compose.override.yml, so `docker compose ps / logs / stop /
# down` in this directory covers every slot. Slots: vm-x64-1, vm-x64-2, ...,
# vm-arm64-1, ... (each with its firewall-<arch>-<n> and volume
# <repo>-runner_vm-<arch>-<n>); runners and VMs are named <repo>-vm-<random>,
# <repo>-vm-2-<random>, <repo>-vm-arm64-<random>, ... The prepared VM images
# are built once for all slots by builder-x64 / builder-arm64 (volume
# <repo>-runner_golden, read-only in the slots).
#
# Token (GITHUB_TOKEN in .env), first found wins: GITHUB_TOKEN (environment
# or .env), GITHUB_PAT, or the GitHub CLI (`gh auth token`). Fine-grained
# token: repository "Administration: Read and write", or organization
# "Self-hosted runners: Read and write". It is kept in .env (mode 600) and
# passed only to the QEMU container, never into a VM.
# Running it again rebuilds and restarts the slots (running jobs are cancelled).
set -euo pipefail

cd "$(dirname "$0")"

die() { echo "setup: $*" >&2; exit 1; }

url=""
count_x64="${RUNNER_COUNT:-}"
count_arm64=""
while [ $# -gt 0 ]; do
  case "$1" in
    --count|--x64) count_x64="${2:-}"; shift 2 ;;
    --count=*|--x64=*) count_x64="${1#*=}"; shift ;;
    --arm64) count_arm64="${2:-}"; shift 2 ;;
    --arm64=*) count_arm64="${1#*=}"; shift ;;
    -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) url="$1"; shift ;;
  esac
done

command -v docker >/dev/null || die "docker is not installed"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is not installed"
command -v curl >/dev/null || die "curl is not installed"
[ -c /dev/kvm ] || die "/dev/kvm is missing: enable virtualization (VT-x / AMD-V, or nested virtualization) on this host"

[ -f .env ] || cp .env.example .env
chmod 600 .env
# Edited or copied on Windows: CRLF would end up in every value.
sed -i 's/\r$//' .env

env_get() { sed -n "s/^$1=//p" .env | tail -n1; }
# KEY VALUE (VALUE without newlines): an existing line is changed where it is
# (the layout and comments of .env stay as they are; duplicates go), as is a
# commented-out example line ("# KEY=..."); a new key is added at the end,
# below a "written by setup.sh" heading.
env_section="# --- Written by setup.sh (kept up to date; no need to edit) ---"
env_set() {
  local tmp
  tmp="$(mktemp)"
  if grep -q "^$1=" .env; then
    K="$1" V="$2" awk '
      index($0, ENVIRON["K"] "=") == 1 { if (!done) print ENVIRON["K"] "=" ENVIRON["V"]; done = 1; next }
      { print }' .env > "$tmp"
  elif grep -q "^# $1=" .env; then
    K="$1" V="$2" awk '
      !done && index($0, "# " ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; done = 1; next }
      { print }' .env > "$tmp"
  else
    cat .env > "$tmp"
    [ -z "$(tail -c1 "$tmp")" ] || echo >> "$tmp" # last line without newline
    grep -qxF "$env_section" "$tmp" || printf '\n%s\n' "$env_section" >> "$tmp"
    printf '%s=%s\n' "$1" "$2" >> "$tmp"
  fi
  cat "$tmp" > .env
  rm -f "$tmp"
}

# QEMU runs as an unprivileged user (uid 10001) and opens /dev/kvm through
# the device's group.
kvm_gid="$(stat -c %g /dev/kvm)"
kvm_mode="$(stat -c %a /dev/kvm)"
kvm_group_rw="${kvm_mode: -2:1}" kvm_other_rw="${kvm_mode: -1}"
case "$kvm_group_rw$kvm_other_rw" in
  [67]?|?[67]) ;; # its group (or everyone) may read and write
  *) die "/dev/kvm (mode $kvm_mode) is not readable and writable by its group; check the host's udev rules (usually group kvm, mode 0660)" ;;
esac
env_set KVM_GID "$kvm_gid"

# --- where to register ---------------------------------------------------------------
[ -n "$url" ] || url="$(env_get RUNNER_URL)"
case "$url" in *OWNER/REPO*) url="" ;; esac
if [ -z "$url" ]; then
  remote="$(git remote get-url origin 2>/dev/null || true)"
  case "$remote" in
    git@github.com:*) url="https://github.com/${remote#git@github.com:}" ;;
    ssh://git@github.com/*) url="https://github.com/${remote#ssh://git@github.com/}" ;;
    https://*github.com/*) url="https://github.com/${remote#*github.com/}" ;;
  esac
  url="${url%.git}"
fi
url="${url%/}"
[[ "$url" =~ ^https://github\.com/([A-Za-z0-9_.-]+)(/([A-Za-z0-9_.-]+))?$ ]] \
  || die "set RUNNER_URL in .env (https://github.com/OWNER/REPO or https://github.com/ORG)"
owner="${BASH_REMATCH[1]}" repo="${BASH_REMATCH[3]}"
if [ -n "$repo" ]; then
  scope="repos/$owner/$repo"
else
  scope="orgs/$owner"
fi
env_set RUNNER_URL "$url"

# Names (Compose project = volume, containers; runners and VMs) come
# from the repository name, or the organization name: lowercase a-z 0-9 _ -.
slug="$(printf '%s' "${repo:-$owner}" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-' | cut -c1-32 \
  | sed 's/^[-_]*//; s/[-_]*$//')"
slug="${slug:-gha}"
old_project="$(env_get COMPOSE_PROJECT_NAME)"
old_project="${old_project:-gha-runner}" # name before it came from RUNNER_URL
base_project="$slug-runner"
# Also read by plain `docker compose ...` in this directory (all slots).
env_set COMPOSE_PROJECT_NAME "$base_project"
# The prepared images: one volume for all slots, written only by the builders.
golden_volume="${base_project}_golden"
env_set GOLDEN_VOLUME "$golden_volume"

# --- token ---------------------------------------------------------------------------------
token="${GITHUB_TOKEN:-$(env_get GITHUB_TOKEN)}"
[ -n "$token" ] || token="${GITHUB_PAT:-}"
if [ -z "$token" ] && command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
  token="$(gh auth token)"
fi
[ -n "$token" ] || die "a token is needed: put GITHUB_TOKEN in .env, set GITHUB_PAT, or run \`gh auth login\`"
[[ "$token" =~ ^[A-Za-z0-9_.-]{20,2048}$ ]] || die "the token has unexpected characters"
code="$(curl -s -o /dev/null -w '%{http_code}' \
  -H "Authorization: Bearer $token" -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/$scope/actions/runners?per_page=1")"
[ "$code" = 200 ] || die "the token cannot manage the runners of $url (HTTP $code); needed: repository \"Administration: Read and write\" or organization \"Self-hosted runners: Read and write\""
env_set GITHUB_TOKEN "$token"
# Not used any more (one-time runners need no registration token; the only
# label is ubuntu-<arch>).
sed -i '/^RUNNER_TOKEN=/d' .env
if grep -q '^RUNNER_LABELS=' .env; then
  echo "setup: RUNNER_LABELS is not used any more (labels: ubuntu-x64 / ubuntu-arm64); removed from .env"
  sed -i '/^RUNNER_LABELS=/d' .env
fi

# This host's own addresses (also public ones): the VMs may not reach them
# (SSH, the Docker API or other services of the host).
host_addrs="$(ip -o addr show scope global 2>/dev/null \
  | awk '{split($4, a, "/"); print a[1]}' | sort -u | paste -sd, -)" || true
[ -n "$host_addrs" ] || echo "setup: WARNING: could not list this host's addresses (ip); they stay reachable unless private"
env_set RUNNER_HOST_ADDRESSES "$host_addrs"

egress="$(env_get RUNNER_EGRESS_IPV4)"
if [ -n "$egress" ]; then
  [[ "$egress" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "RUNNER_EGRESS_IPV4 must be an IPv4 address of this host"
  case ",$host_addrs," in
    *",$egress,"*) ;;
    *) die "RUNNER_EGRESS_IPV4=$egress is not an address of this host (${host_addrs:-none found})" ;;
  esac
fi

prefix="$(env_get RUNNER_NAME_PREFIX)"
prefix="${prefix:-$slug-vm}"
[[ "$prefix" =~ ^[A-Za-z0-9_.-]{1,40}$ ]] || die "invalid RUNNER_NAME_PREFIX"
# Slot $2 of architecture $1: its runner name prefix and its /vm volume.
name_of() {
  local p="$prefix"
  [ "$1" = x64 ] || p="$p-$1"
  if [ "$2" = 1 ]; then echo "$p"; else echo "$p-$2"; fi
}
volume_of() { echo "${base_project}_vm-$1-$2"; }
# Slots of older versions: one Compose project each (<repo>-runner,
# <repo>-runner-2, <repo>-runner-arm64, ...) and the image project.
old_slot_project() { # $1 base name, $2 arch, $3 index
  local p="$1"
  [ "$2" = x64 ] || p="$p-$2"
  if [ "$3" = 1 ]; then echo "$p"; else echo "$p-$3"; fi
}
slot_exists() { # $1 arch, $2 index (this version, or the older layout)
  docker volume inspect "$(volume_of "$1" "$2")" >/dev/null 2>&1 \
    || docker volume inspect "$(old_slot_project "$base_project" "$1" "$2")_vm" >/dev/null 2>&1
}
existing_slots() { # $1 arch: slots that exist (at least 1)
  local n=1
  while slot_exists "$1" $((n + 1)); do n=$((n + 1)); done
  echo "$n"
}

case "$(uname -m)" in
  x86_64) host_arch=x64 ;;
  aarch64) host_arch=arm64 ;;
  *) die "unsupported host architecture $(uname -m)" ;;
esac
# Without --x64 / --arm64: keep as many slots as exist (at least 1 of each).
[ -n "$count_x64" ] || count_x64="$(existing_slots x64)"
[ -n "$count_arm64" ] || count_arm64="$(existing_slots arm64)"
[[ "$count_x64" =~ ^[0-9]{1,2}$ ]] || die "--x64 must be 0-99"
[[ "$count_arm64" =~ ^[0-9]{1,2}$ ]] || die "--arm64 must be 0-99"
count_x64=$((10#$count_x64)) count_arm64=$((10#$count_arm64))
[ $((count_x64 + count_arm64)) -gt 0 ] || die "no slots: --x64 and --arm64 are both 0"
archs=()
[ "$count_x64" -eq 0 ] || archs+=(x64)
[ "$count_arm64" -eq 0 ] || archs+=(arm64)
count_of() { if [ "$1" = x64 ]; then echo "$count_x64"; else echo "$count_arm64"; fi; }
echo "setup: $url, $count_x64 x64 slot(s) (runs-on: ubuntu-x64), $count_arm64 arm64 slot(s) (runs-on: ubuntu-arm64)"
for a in "${archs[@]}"; do
  [ "$a" = "$host_arch" ] || echo "setup: $a VMs are emulated on this $host_arch host (QEMU TCG): many times slower"
done
slots=() # "arch index"
for a in "${archs[@]}"; do
  for i in $(seq 1 "$(count_of "$a")"); do slots+=("$a $i"); done
done

# --- the services: docker-compose.override.yml ------------------------------------------
# Every slot (firewall + vm), the image builders and their firewall are
# services of this one Compose project, extended from the templates in
# docker-compose.yml. Compose reads the file by itself, so `docker compose ps
# / logs / stop / down` in this directory covers all of them.
override=docker-compose.override.yml
marker="# Generated by setup.sh from .env and its options; edit those instead."
old_marker="# Generated by setup.sh from .env; edit .env instead."
if [ -f "$override" ]; then
  case "$(head -n1 "$override")" in
    "$marker"|"$old_marker") ;;
    *) die "$override was not written by setup.sh; setup.sh now writes the slots into it. Move your settings elsewhere (e.g. a docker-compose.local.yml with COMPOSE_FILE) and run it again" ;;
  esac
fi
firewall_service() { # $1 service, $2 container name
  printf '  %s:\n    extends: {file: docker-compose.yml, service: firewall}\n    profiles: !reset []\n    container_name: %s\n' "$1" "$2"
}
uses_firewall() { # $1 firewall service
  printf '    network_mode: service:%s\n    depends_on: !override\n      %s:\n        condition: service_healthy\n' "$1" "$1"
}
tmp="$(mktemp)"
{
  echo "$marker"
  echo "# Slots: bash setup.sh --x64 N --arm64 N"
  echo "services:"
  firewall_service firewall-image "$base_project-firewall-image"
  for a in "${archs[@]}"; do
    printf '  builder-%s:\n    extends: {file: docker-compose.yml, service: builder}\n    profiles: !reset []\n    container_name: %s\n' \
      "$a" "$base_project-builder-$a"
    uses_firewall firewall-image
    printf '    environment:\n      RUNNER_NAME: "%s"\n      VM_ARCH: %s\n' "$prefix" "$a"
  done
  for slot in "${slots[@]}"; do
    read -r a i <<<"$slot"
    firewall_service "firewall-$a-$i" "$base_project-firewall-$a-$i"
    printf '  vm-%s-%s:\n    extends: {file: docker-compose.yml, service: vm}\n    profiles: !reset []\n    container_name: %s\n' \
      "$a" "$i" "$base_project-vm-$a-$i"
    uses_firewall "firewall-$a-$i"
    printf '    environment:\n      RUNNER_NAME: "%s"\n      VM_ARCH: %s\n' "$(name_of "$a" "$i")" "$a"
    printf '    volumes:\n      - vm-%s-%s:/vm\n' "$a" "$i"
  done
  echo "volumes:"
  for slot in "${slots[@]}"; do
    read -r a i <<<"$slot"
    printf '  vm-%s-%s:\n' "$a" "$i"
  done
  if [ -n "$egress" ]; then
    printf 'networks:\n  runner:\n    driver_opts:\n      # Source address of runner traffic (SNAT).\n      com.docker.network.host_ipv4: "%s"\n' "$egress"
  fi
} > "$tmp"
mv "$tmp" "$override"
chmod 0644 "$override"
[ -z "$egress" ] || echo "setup: runner traffic leaves from $egress"
docker compose config -q || die "$override does not work with this docker compose (2.24 or later is needed)"

# --- start ---------------------------------------------------------------------------------------
docker compose --profile template build -q vm

image="$(docker compose --profile template config --images 2>/dev/null | head -n1)"
image="${image:-gha-runner-vm:latest}"

# Older versions ran every slot (and the image builder) as its own Compose
# project, also under a previous name (before it came from RUNNER_URL, or
# another RUNNER_URL): those keep running next to this one until removed
# here. Their /vm volumes hold only throw-away job disks.
remove_old_layout() { # $1 base project name
  local a n p v
  for a in x64 arm64; do
    n=1
    while :; do
      p="$(old_slot_project "$1" "$a" "$n")"
      [ "$p" = "$base_project" ] || [ -n "$(docker ps -aq --filter "label=com.docker.compose.project=$p")" ] \
        || docker volume inspect "${p}_vm" >/dev/null 2>&1 || break
      if [ "$p" != "$base_project" ]; then
        # Its containers (whatever the services were then) get the stop
        # signal: the runner registrations are removed.
        docker ps -aq --filter "label=com.docker.compose.project=$p" | xargs -r docker stop -t 180 >/dev/null 2>&1 || true
        docker ps -aq --filter "label=com.docker.compose.project=$p" | xargs -r docker rm -f >/dev/null 2>&1 || true
        docker network rm "${p}_runner" >/dev/null 2>&1 || true
      fi
      v="${p}_vm"
      if docker volume inspect "$v" >/dev/null 2>&1 && docker volume rm "$v" >/dev/null 2>&1; then
        echo "setup: removed $v (slot volume of an older version)"
      fi
      n=$((n + 1))
    done
  done
  p="$1-image"
  if [ -n "$(docker ps -aq --filter "label=com.docker.compose.project=$p")" ]; then
    echo "setup: removing $p (image builder of an older version)"
    docker ps -aq --filter "label=com.docker.compose.project=$p" | xargs -r docker stop -t 180 >/dev/null 2>&1 || true
    docker ps -aq --filter "label=com.docker.compose.project=$p" | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker network rm "${p}_runner" >/dev/null 2>&1 || true
  fi
}

# Recreated (volumes kept), so changed settings and network options take
# effect; slots that are not wanted any more go with their volumes.
echo "setup: stopping the running slots (running jobs are cancelled)"
docker compose --profile template down --remove-orphans >/dev/null 2>&1 || true
remove_old_layout "$base_project"
[ "$old_project" = "$base_project" ] || remove_old_layout "$old_project"
for v in $(docker volume ls -q | grep -E "^${base_project}_vm-(x64|arm64)-[0-9]+$" || true); do
  keep=false
  for slot in "${slots[@]}"; do
    read -r a i <<<"$slot"
    [ "$v" != "$(volume_of "$a" "$i")" ] || keep=true
  done
  if ! $keep && docker volume rm "$v" >/dev/null 2>&1; then
    echo "setup: removed $v (slot not wanted any more)"
  fi
done

# The image volume: created here (external in docker-compose.yml, so `down -v`
# keeps it), owned by the qemu user. The builders keep it up to date.
docker volume inspect "$golden_volume" >/dev/null 2>&1 \
  || docker volume create "$golden_volume" >/dev/null \
  || die "could not create the volume $golden_volume"
docker run --rm --user 0:0 --network none --entrypoint sh -v "$golden_volume:/golden" "$image" \
  -c 'chown -R 10001:10001 /golden && chmod 0700 /golden' \
  || die "could not hand the volume $golden_volume over to the qemu user"

docker compose up -d --remove-orphans
echo "setup: started $base_project: builder(s) ${archs[*]/#/builder-}, slot(s) $(for s in "${slots[@]}"; do read -r a i <<<"$s"; printf 'vm-%s-%s ' "$a" "$i"; done)"
echo "setup: the first start prepares the VM images (Docker, runner); this takes several minutes"

fatal='^[^|]*\| vm: .*(missing|invalid|must be|must not|mismatch|not accessible|not writable|not found)'
builder_ok=true
failed=()
for slot in "${slots[@]}"; do
  read -r arch i <<<"$slot"
  service="vm-$arch-$i"
  if [ "$arch" != "$host_arch" ]; then
    # Emulated: its first image takes hours; not waited for.
    echo "setup: $service (emulated $arch) starts taking jobs once its VM image is ready; follow it with: docker compose logs -f builder-$arch"
    continue
  fi
  ok=false
  for _ in $(seq 1 1800); do
    logs="$(docker compose logs "$service" 2>/dev/null || true)"
    if grep -q 'Listening for Jobs' <<<"$logs"; then
      ok=true
      break
    fi
    if grep -qE "GitHub refused|$fatal" <<<"$logs" \
      || [ -z "$(docker compose ps -q "$service" 2>/dev/null)" ]; then
      break
    fi
    # The slots wait for the first image; stop waiting when its build failed.
    blogs="$(docker compose logs "builder-$arch" 2>/dev/null || true)"
    if grep -qE "runner-setup: (failed|expected)|preparing the VM image failed|$fatal" <<<"$blogs" \
      || [ -z "$(docker compose ps -q "builder-$arch" 2>/dev/null)" ]; then
      if $builder_ok; then
        docker compose logs --tail 40 "builder-$arch" >&2 || true
        builder_ok=false
      fi
      break
    fi
    sleep 2
  done
  if $ok; then
    echo "setup: $service is waiting for jobs (runs-on: ubuntu-$arch)"
  elif ! $builder_ok; then
    # Kept running: it starts as soon as a later build attempt succeeds.
    echo "setup: $service waits for the VM image"
  else
    docker compose logs --tail 40 "$service" >&2 || true
    docker compose stop "$service" >/dev/null 2>&1 || true
    failed+=("$service")
  fi
done

if [ "$old_project" != "$base_project" ] && docker volume inspect "${old_project}_golden" >/dev/null 2>&1; then
  echo "setup: remove the image volume of the previous name with: docker volume rm ${old_project}_golden"
fi

$builder_ok || die "preparing the VM image failed (docker compose logs builder-<arch>; it retries every 10 min)"
[ ${#failed[@]} -eq 0 ] || die "did not come up: ${failed[*]} (see the log above)"
echo "setup: done. Every job runs in a new Ubuntu 26.04 VM that is deleted afterwards (runs-on: ${archs[*]/#/ubuntu-})."
echo "setup: all slots are in this directory's Compose project: docker compose ps / logs -f / stop / down"

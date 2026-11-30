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
# Each slot is its own Compose project named after the repository (or the
# organization) of RUNNER_URL: <repo>-runner, <repo>-runner-2, ... for x64,
# <repo>-runner-arm64, <repo>-runner-arm64-2, ... for arm64. Its volume
# (<project>_vm) and containers carry that name; the runners and VMs are
# named <repo>-vm-<random>, <repo>-vm-2-<random>, <repo>-vm-arm64-<random>, ...
# The prepared VM images are built once for all slots by <repo>-runner-image
# (volume <repo>-runner_golden, read-only in the slots).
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
    -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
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
# Also read by plain `docker compose ...` in this directory (first slot).
env_set COMPOSE_PROJECT_NAME "$base_project"
# The prepared images: one volume for all slots, written only by the builder.
builder_project="$base_project-image"
golden_volume="${base_project}_golden"
env_set GOLDEN_VOLUME "$golden_volume"

# --- token ---------------------------------------------------------------------------------
token="${GITHUB_TOKEN:-$(env_get GITHUB_TOKEN)}"
[ -n "$token" ] || token="${GITHUB_PAT:-}"
if [ -z "$token" ] && command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
  token="$(gh auth token)"
fi
[ -n "$token" ] || die "a token is needed: put GITHUB_TOKEN in .env, set GITHUB_PAT, or run \`gh auth login\`"
[[ "$token" =~ ^[A-Za-z0-9_]{20,255}$ ]] || die "the token has unexpected characters"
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

# Runner network options that need a value (Compose cannot leave them out
# when empty): written into docker-compose.override.yml, removed when unset.
override=docker-compose.override.yml
marker="# Generated by setup.sh from .env; edit .env instead."
egress="$(env_get RUNNER_EGRESS_IPV4)"
if [ -n "$egress" ]; then
  [[ "$egress" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "RUNNER_EGRESS_IPV4 must be an IPv4 address of this host"
  case ",$host_addrs," in
    *",$egress,"*) ;;
    *) die "RUNNER_EGRESS_IPV4=$egress is not an address of this host (${host_addrs:-none found})" ;;
  esac
  printf '%s\nnetworks:\n  runner:\n    driver_opts:\n      # Source address of runner traffic (SNAT).\n      com.docker.network.host_ipv4: "%s"\n' \
    "$marker" "$egress" > "$override"
  echo "setup: runner traffic leaves from $egress"
elif [ -f "$override" ]; then
  if [ "$(head -n1 "$override")" = "$marker" ]; then
    rm -f "$override"
  else
    echo "setup: WARNING: $override was not written by setup.sh; it is used as it is"
  fi
fi

prefix="$(env_get RUNNER_NAME_PREFIX)"
prefix="${prefix:-$slug-vm}"
# Slot $2 of architecture $1: Compose project and runner name prefix.
project_of() {
  local p="$base_project"
  [ "$1" = x64 ] || p="$p-$1"
  if [ "$2" = 1 ]; then echo "$p"; else echo "$p-$2"; fi
}
name_of() {
  local p="$prefix"
  [ "$1" = x64 ] || p="$p-$1"
  if [ "$2" = 1 ]; then echo "$p"; else echo "$p-$2"; fi
}
existing_slots() { # $1 arch: slots with a volume (at least 1)
  local n=1
  while docker volume inspect "$(project_of "$1" $((n + 1)))_vm" >/dev/null 2>&1; do
    n=$((n + 1))
  done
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

# --- start ---------------------------------------------------------------------------------------
docker compose build -q

# Slots under the previous name (before it came from RUNNER_URL, or another
# RUNNER_URL) would keep running the old version next to the new one: stopped
# and removed here, their volumes are kept (see the hint at the end).
if [ "$old_project" != "$base_project" ]; then
  old="$old_project" n=1
  while docker volume inspect "${old}_vm" >/dev/null 2>&1; do
    echo "setup: stopping $old (previous name)"
    docker compose -p "$old" down --remove-orphans >/dev/null 2>&1 || true
    n=$((n + 1))
    old="$old_project-$n"
  done
  docker compose -p "$old_project-image" --profile builder down --remove-orphans >/dev/null 2>&1 || true
fi

image="$(docker compose config --images 2>/dev/null | head -n1)"
image="${image:-gha-runner-vm:latest}"

# The image volume: created here (external in docker-compose.yml, so `down -v`
# of a slot keeps it), owned by the qemu user. The builder keeps it up to date.
docker volume inspect "$golden_volume" >/dev/null 2>&1 \
  || docker volume create "$golden_volume" >/dev/null \
  || die "could not create the volume $golden_volume"
docker run --rm --user 0:0 --network none --entrypoint sh -v "$golden_volume:/golden" "$image" \
  -c 'chown -R 10001:10001 /golden && chmod 0700 /golden' \
  || die "could not hand the volume $golden_volume over to the qemu user"
docker compose -p "$builder_project" --profile builder down --remove-orphans >/dev/null 2>&1 || true
builders=()
for a in "${archs[@]}"; do builders+=("builder-$a"); done
RUNNER_NAME="$prefix" docker compose -p "$builder_project" --profile builder up -d firewall "${builders[@]}"
echo "setup: $builder_project prepares the VM images (${archs[*]}) for all slots"

slots=() # "arch index"
for a in "${archs[@]}"; do
  for i in $(seq 1 "$(count_of "$a")"); do slots+=("$a $i"); done
done
for slot in "${slots[@]}"; do
  read -r arch i <<<"$slot"
  project="$(project_of "$arch" "$i")"
  # Recreated (volumes kept), so changed network options take effect.
  docker compose -p "$project" down --remove-orphans >/dev/null 2>&1 || true
  # QEMU runs as uid 10001: an existing volume (older versions ran as root)
  # gets that owner. A new volume takes it over from the image.
  if docker volume inspect "${project}_vm" >/dev/null 2>&1; then
    docker run --rm --user 0:0 --network none --entrypoint sh -v "${project}_vm:/vm" "$image" \
      -c 'chown -R 10001:10001 /vm && chmod 0700 /vm' \
      || die "could not hand the volume ${project}_vm over to the qemu user"
  fi
  RUNNER_NAME="$(name_of "$arch" "$i")" VM_ARCH="$arch" docker compose -p "$project" up -d
done
echo "setup: started; the first start prepares the VM image (Docker, runner) and takes several minutes"

fatal='^vm: .*(missing|invalid|must be|must not|mismatch|not accessible|not writable|not found)'
builder_ok=true
failed=()
for slot in "${slots[@]}"; do
  read -r arch i <<<"$slot"
  project="$(project_of "$arch" "$i")"
  if [ "$arch" != "$host_arch" ]; then
    # Emulated: its first image takes hours; not waited for.
    echo "setup: $project (emulated $arch) starts taking jobs once its VM image is ready; follow it with: docker compose -p $builder_project logs -f builder-$arch"
    continue
  fi
  ok=false
  for _ in $(seq 1 1800); do
    logs="$(docker compose -p "$project" logs vm 2>/dev/null || true)"
    if grep -q 'Listening for Jobs' <<<"$logs"; then
      ok=true
      break
    fi
    if grep -qE "GitHub refused|$fatal" <<<"$logs" \
      || [ -z "$(docker compose -p "$project" ps -q vm 2>/dev/null)" ]; then
      break
    fi
    # The slots wait for the first image; stop waiting when its build failed.
    blogs="$(docker compose -p "$builder_project" logs "builder-$arch" 2>/dev/null || true)"
    if grep -qE "runner-setup: (failed|expected)|preparing the VM image failed|$fatal" <<<"$blogs" \
      || [ -z "$(docker compose -p "$builder_project" ps -q "builder-$arch" 2>/dev/null)" ]; then
      if $builder_ok; then
        docker compose -p "$builder_project" logs --tail 40 "builder-$arch" >&2 || true
        builder_ok=false
      fi
      break
    fi
    sleep 2
  done
  if $ok; then
    echo "setup: $project is waiting for jobs"
  elif ! $builder_ok; then
    # Kept running: it starts as soon as a later build attempt succeeds.
    echo "setup: $project waits for the VM image"
  else
    docker compose -p "$project" logs --tail 40 vm >&2 || true
    docker compose -p "$project" stop >/dev/null 2>&1 || true
    failed+=("$project")
  fi
done

for a in x64 arm64; do
  extra=$(($(count_of "$a") + 1))
  while docker volume inspect "$(project_of "$a" "$extra")_vm" >/dev/null 2>&1; do
    echo "setup: $(project_of "$a" "$extra") also exists; remove it with: docker compose -p $(project_of "$a" "$extra") down -v"
    extra=$((extra + 1))
  done
done

if [ "$old_project" != "$base_project" ]; then
  old="$old_project" n=1
  while docker volume inspect "${old}_vm" >/dev/null 2>&1; do
    echo "setup: $old (the previous name) was stopped; remove its volume with: docker compose -p $old down -v"
    n=$((n + 1))
    old="$old_project-$n"
  done
  if docker volume inspect "${old_project}_golden" >/dev/null 2>&1; then
    echo "setup: remove the image volume of the previous name with: docker volume rm ${old_project}_golden"
  fi
fi

$builder_ok || die "preparing the VM image failed in $builder_project (see the log above; it retries every 10 min)"
[ ${#failed[@]} -eq 0 ] || die "did not come up: ${failed[*]} (see the log above)"
echo "setup: done. Every job runs in a new Ubuntu 26.04 VM that is deleted afterwards (runs-on: ${archs[*]/#/ubuntu-})."

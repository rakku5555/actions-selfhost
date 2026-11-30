# Self-hosted GitHub Actions runner in a KVM virtual machine.
#
# This container only runs QEMU. The runner, Docker and every job run inside
# an Ubuntu 26.04 VM with its own kernel, so privileged containers, binfmt_misc
# registrations or kernel exploits in a job reach the guest kernel, never the
# host's. The container itself needs no privileges: only /dev/kvm.
FROM debian:trixie-slim

# QEMU for both VM architectures (VM_ARCH x64 / arm64), on either host: the
# host's own one runs with KVM, the other one is emulated (TCG).
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends qemu-system-x86 qemu-system-arm qemu-efi-aarch64 \
      qemu-utils genisoimage curl ca-certificates socat jq nftables; \
    test -s /usr/share/qemu-efi-aarch64/QEMU_EFI.fd; \
    rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /usr/local/bin/vm-entrypoint
COPY firewall.sh /usr/local/bin/vm-firewall
COPY guest/ /usr/local/share/runner-guest/
RUN chmod 0755 /usr/local/bin/vm-entrypoint /usr/local/bin/vm-firewall

# QEMU runs as this unprivileged user, never as root. /vm (the job's disk)
# and /golden (the prepared images; read-only in the vm containers) belong to
# it only; a new volume takes over this ownership.
RUN groupadd -g 10001 qemu \
 && useradd -u 10001 -g 10001 -M -d /nonexistent -s /usr/sbin/nologin qemu \
 && install -d -o qemu -g qemu -m 0700 /vm /golden
USER 10001:10001

VOLUME /vm
STOPSIGNAL SIGTERM
ENTRYPOINT ["vm-entrypoint"]

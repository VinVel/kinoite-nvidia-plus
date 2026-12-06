#!/usr/bin/env bash
set -euo pipefail

kernel_rpm=(/tmp/ogc-kernel-rpms/kernel-core-*.rpm)
(( ${#kernel_rpm[@]} == 1 ))
kernel="$(rpm -qp --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}' "${kernel_rpm[0]}")"
fedora_version="$(rpm -E '%fedora')"
if [[ "$kernel" != *".fc${fedora_version}."* ]]; then
    echo "OGC kernel $kernel does not match Fedora $fedora_version" >&2
    exit 1
fi

find_rpm() {
    local directory="$1" pattern="$2"
    find "$directory" -maxdepth 2 -type f -name "$pattern" -print -quit
}

v4l2="$(find_rpm /tmp/ogc-common/kmods "kmod-v4l2loopback-${kernel}-*.rpm")"
kvmfr="$(find_rpm /tmp/ogc-extra/kmods "kmod-kvmfr-${kernel}-*.rpm")"
nvidia="$(find_rpm /tmp/ogc-nvidia/kmods "kmod-nvidia-${kernel}-*.rpm")"
for rpm_file in "$v4l2" "$kvmfr" "$nvidia"; do
    if [[ -z "$rpm_file" ]]; then
        echo "No matching signed module RPM for OGC kernel $kernel" >&2
        exit 1
    fi
done

# Kernel RPM triggers normally generate an initramfs before the modules exist.
for hook in 05-rpmostree.install 50-dracut.install; do
    if [[ -f "/usr/lib/kernel/install.d/$hook" ]]; then
        mv "/usr/lib/kernel/install.d/$hook" "/usr/lib/kernel/install.d/$hook.ogc-backup"
        printf '#!/bin/sh\nexit 0\n' > "/usr/lib/kernel/install.d/$hook"
        chmod +x "/usr/lib/kernel/install.d/$hook"
    fi
done

for package in kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra kernel-tools kernel-tools-libs; do
    if rpm -q "$package" >/dev/null 2>&1; then
        rpm -e --nodeps "$package"
    fi
done
rm -rf /usr/lib/modules

dnf5 install -y /tmp/ogc-kernel-rpms/kernel-[0-9]*.rpm \
    /tmp/ogc-kernel-rpms/kernel-core-*.rpm \
    /tmp/ogc-kernel-rpms/kernel-modules-*.rpm \
    /tmp/ogc-kernel-rpms/kernel-devel-*.rpm

addons="$(find_rpm /tmp/ogc-common/ublue-os 'ublue-os-akmods-addons-*.rpm')"
kvmfr_common="$(find_rpm /tmp/ogc-extra/extra 'kvmfr-*.rpm')"
if [[ -z "$addons" || -z "$kvmfr_common" ]]; then
    echo "Missing akmods support or kvmfr userspace RPM" >&2
    exit 1
fi
dnf5 install -y "$addons"
dnf5 install -y "$v4l2" "$kvmfr_common" "$kvmfr"

IMAGE_NAME=SKIP_PACKAGE_INSTALL AKMODNV_PATH=/tmp/ogc-nvidia MULTILIB=0 \
    bash /tmp/ogc-nvidia/ublue-os/nvidia-install.sh

for hook in 05-rpmostree.install 50-dracut.install; do
    if [[ -f "/usr/lib/kernel/install.d/$hook.ogc-backup" ]]; then
        mv -f "/usr/lib/kernel/install.d/$hook.ogc-backup" "/usr/lib/kernel/install.d/$hook"
    fi
done

DRACUT_NO_XATTR=1 dracut --no-hostonly --kver "$kernel" --reproducible \
    -f "/usr/lib/modules/$kernel/initramfs.img"
chmod 0600 "/usr/lib/modules/$kernel/initramfs.img"

for module in kvmfr v4l2loopback nvidia; do
    module_file="$(modinfo -k "$kernel" -n "$module")"
    signer="$(modinfo -F signer "$module_file")"
    if [[ -z "$signer" ]]; then
        echo "Unsigned kernel module: $module_file" >&2
        exit 1
    fi
    printf '%s: %s (%s)\n' "$module" "$module_file" "$signer"
done

# bootc installs the kernel from /usr/lib/modules; the RPM's /boot files must
# not be carried into the image or copied onto an installed system.
find /boot -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +

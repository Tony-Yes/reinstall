#!/bin/sh
# Stop active md arrays and wipe RAID/GPT/ESP remnants on target disks.
# Usage: raid-clean.sh /dev/sda /dev/sdb [...]

set -u

if [ "$#" -eq 0 ]; then
    echo "raid-clean.sh: no target disks specified" >&2
    exit 1
fi

if command -v mdadm >/dev/null 2>&1; then
    mdadm --stop --scan 2>/dev/null || true
    for md in /dev/md[0-9]* /dev/md/*; do
        [ -e "$md" ] || continue
        mdadm --stop "$md" 2>/dev/null || true
    done
fi

for disk in "$@"; do
    [ -b "$disk" ] || continue
    name=${disk##*/}
    for part in /sys/block/"$name"/"$name"*; do
        [ -d "$part" ] || continue
        pdev="/dev/${part##*/}"
        [ -b "$pdev" ] || continue
        if command -v mdadm >/dev/null 2>&1; then
            mdadm --zero-superblock --force "$pdev" 2>/dev/null || true
        fi
        if command -v wipefs >/dev/null 2>&1; then
            wipefs -af "$pdev" 2>/dev/null || true
        fi
    done
    if command -v mdadm >/dev/null 2>&1; then
        mdadm --zero-superblock --force "$disk" 2>/dev/null || true
    fi
    if command -v wipefs >/dev/null 2>&1; then
        wipefs -af "$disk" 2>/dev/null || true
    fi
    # Zero first 2 MiB (MBR/primary GPT/ESP header)
    dd if=/dev/zero of="$disk" bs=1M count=2 conv=fsync 2>/dev/null || true
    # Zero last 2 MiB (backup GPT & md 0.90/1.0 superblocks)
    if command -v blockdev >/dev/null 2>&1; then
        bytes=$(blockdev --getsize64 "$disk" 2>/dev/null || echo 0)
        total_mb=$((bytes / 1048576))
        if [ "$total_mb" -gt 4 ]; then
            dd if=/dev/zero of="$disk" bs=1M seek=$((total_mb - 2)) count=2 conv=fsync 2>/dev/null || true
        fi
    fi
    if command -v blockdev >/dev/null 2>&1; then
        blockdev --rereadpt "$disk" 2>/dev/null || true
    fi
    if command -v partprobe >/dev/null 2>&1; then
        partprobe "$disk" 2>/dev/null || true
    fi
done

exit 0

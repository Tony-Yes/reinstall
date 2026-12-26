#!/bin/sh
# Stop MD arrays belonging solely to target disks and wipe RAID/GPT/ESP remnants.
# Usage: raid-clean.sh [--min-disks N] /dev/sda /dev/sdb [...]

set -u

min_disks=1
min_sectors=8388608
while [ "$#" -gt 0 ]; do
    case "$1" in
        --min-disks)
            shift
            min_disks=${1:-1}
            shift
            ;;
        --min-sectors)
            shift
            min_sectors=${1:-8388608}
            shift
            ;;
        *) break ;;
    esac
done

if [ "$#" -eq 0 ]; then
    echo "raid-clean.sh: no target disks specified" >&2
    exit 1
fi

case "$min_disks" in
    ''|*[!0-9]*) echo "raid-clean.sh: invalid --min-disks: $min_disks" >&2; exit 1 ;;
esac
case "$min_sectors" in
    ''|*[!0-9]*) echo "raid-clean.sh: invalid --min-sectors: $min_sectors" >&2; exit 1 ;;
esac

# Pre-flight validation (read-only) before ANY array stop or disk write.
target_names=""
count=0
for disk in "$@"; do
    case "$disk" in
        /dev/*) ;;
        *) disk="/dev/$disk" ;;
    esac
    [ -b "$disk" ] || { echo "raid-clean.sh: target disk not found: $disk" >&2; exit 1; }
    name=${disk##*/}
    case " $target_names " in
        *" $name "*) echo "raid-clean.sh: duplicate target disk: $disk" >&2; exit 1 ;;
    esac
    ro=$(cat "/sys/block/$name/ro" 2>/dev/null || echo 1)
    [ "$ro" = 0 ] || { echo "raid-clean.sh: target disk is read-only: $disk" >&2; exit 1; }
    sz=$(cat "/sys/block/$name/size" 2>/dev/null || echo 0)
    [ "$sz" -ge "$min_sectors" ] 2>/dev/null || { echo "raid-clean.sh: target disk too small (< $((min_sectors / 2048)) MiB): $disk" >&2; exit 1; }
    while read -r _mdev _mrest; do
        case "$_mdev" in
            "/dev/$name"|"/dev/$name"[0-9]*|"/dev/$name"p[0-9]*)
                echo "raid-clean.sh: target disk or partition is currently mounted: $disk ($_mdev)" >&2
                exit 1
                ;;
        esac
    done </proc/mounts
    if [ -r /proc/swaps ]; then
        while read -r _sdev _srest; do
            case "$_sdev" in
                "/dev/$name"|"/dev/$name"[0-9]*|"/dev/$name"p[0-9]*)
                    echo "raid-clean.sh: target disk or partition is active swap: $disk ($_sdev)" >&2
                    exit 1
                    ;;
            esac
        done </proc/swaps
    fi
    for _h in /sys/block/"$name"/holders/* /sys/block/"$name"/"$name"*/holders/*; do
        [ -e "$_h" ] || continue
        _hn=${_h##*/}
        case "$_hn" in
            md*) ;;
            *) echo "raid-clean.sh: target disk has active non-MD holder $_hn: $disk" >&2; exit 1 ;;
        esac
    done
    target_names="$target_names $name"
    count=$((count + 1))
done

if [ "$count" -lt "$min_disks" ]; then
    echo "raid-clean.sh: expected at least $min_disks disk(s), found $count" >&2
    exit 1
fi

# Stop only MD arrays whose backing disks are all inside target_names.
# Abort if an active array mixes target disks with non-target disks.
resolve_parent_disk() {
    _rp_dev=$1
    _rp_pk=""
    if [ -e "/sys/class/block/$_rp_dev/partition" ]; then
        _rp_real=$(readlink -f "/sys/class/block/$_rp_dev" 2>/dev/null || true)
        [ -n "$_rp_real" ] && _rp_pk=$(readlink -f "$_rp_real/.." 2>/dev/null || true)
        _rp_pk=${_rp_pk##*/}
    else
        _rp_pk=$_rp_dev
    fi
    echo "$_rp_pk"
}

if command -v mdadm >/dev/null 2>&1; then
    to_stop=""
    for md_sys in /sys/block/md*; do
        [ -d "$md_sys/slaves" ] || continue
        md_name=${md_sys##*/}
        has_target=0
        has_other=0
        for s in "$md_sys/slaves"/*; do
            [ -e "$s" ] || continue
            s_name=${s##*/}
            parent=$(resolve_parent_disk "$s_name")
            case " $target_names " in
                *" $parent "*) has_target=1 ;;
                *) has_other=1 ;;
            esac
        done
        if [ "$has_target" = 1 ] && [ "$has_other" = 1 ]; then
            echo "raid-clean.sh: refusing to stop /dev/$md_name (mixes target and non-target disks)" >&2
            exit 1
        fi
        if [ "$has_target" = 0 ] && { [ "$md_name" = md0 ] || [ "$md_name" = md1 ]; }; then
            echo "raid-clean.sh: refusing to wipe: /dev/$md_name is occupied by a non-target MD array" >&2
            exit 1
        fi
        if [ "$has_target" = 1 ]; then
            to_stop="$to_stop /dev/$md_name"
        fi
    done
    for md in $to_stop; do
        mdadm --stop "$md" 2>/dev/null || { echo "raid-clean.sh: failed to stop $md" >&2; exit 1; }
    done
fi

for name in $target_names; do
    for _h in /sys/block/"$name"/holders/* /sys/block/"$name"/"$name"*/holders/*; do
        [ -e "$_h" ] || continue
        echo "raid-clean.sh: target disk /dev/$name still held by ${_h##*/} after stopping MD arrays" >&2
        exit 1
    done
done

for name in $target_names; do
    disk="/dev/$name"
    for part in /sys/block/"$name"/"$name"*; do
        [ -d "$part" ] || continue
        pdev="/dev/${part##*/}"
        [ -b "$pdev" ] || continue
        command -v mdadm >/dev/null 2>&1 && mdadm --zero-superblock --force "$pdev" 2>/dev/null || true
        command -v wipefs >/dev/null 2>&1 && wipefs -af "$pdev" 2>/dev/null || true
    done
    command -v mdadm >/dev/null 2>&1 && mdadm --zero-superblock --force "$disk" 2>/dev/null || true
    command -v wipefs >/dev/null 2>&1 && wipefs -af "$disk" 2>/dev/null || true
    # Zero first 2 MiB (MBR/primary GPT/ESP header)
    dd if=/dev/zero of="$disk" bs=512 count=4096 conv=fsync 2>/dev/null || { echo "raid-clean.sh: failed to zero start of $disk" >&2; exit 1; }
    # Zero exact last 2 MiB in 512-byte sectors (backup GPT & md 0.90/1.0 superblocks)
    sectors=$(cat "/sys/block/$name/size" 2>/dev/null || echo 0)
    if [ "$sectors" -gt 8192 ] 2>/dev/null; then
        dd if=/dev/zero of="$disk" bs=512 seek=$((sectors - 4096)) count=4096 conv=fsync 2>/dev/null || { echo "raid-clean.sh: failed to zero end of $disk" >&2; exit 1; }
    fi
    command -v blockdev >/dev/null 2>&1 && blockdev --rereadpt "$disk" 2>/dev/null || true
    command -v partprobe >/dev/null 2>&1 && partprobe "$disk" 2>/dev/null || true
done

exit 0

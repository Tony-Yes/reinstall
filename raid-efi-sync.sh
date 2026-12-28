#!/bin/sh
# Sync primary UEFI ESP to all secondary RAID member disks and register NVRAM entries.
# Usage: raid-efi-sync.sh <target_root> <efi_rel_dir> <label_prefix> <disk1> <disk2> [...]

set -u

[ -d /sys/firmware/efi ] || exit 0
[ "$#" -ge 5 ] || exit 0

target_root=$1
efi_rel=$2
label_prefix=$3
shift 3
all_disks="$*"

efi_src="${target_root%/}/${efi_rel#/}"
[ -d "$efi_src" ] || { echo "raid-efi-sync.sh: missing $efi_src" >&2; exit 1; }

primary_disk=${1##*/}
mounted_esp=""
if [ -r /proc/mounts ]; then
    while read -r _mdev _mmp _mrest; do
        case "$_mdev" in /dev/*) [ "$_mmp" = "$efi_src" ] && { mounted_esp=$_mdev; break; } ;; esac
    done </proc/mounts
fi
if [ -z "$mounted_esp" ]; then
    mounted_esp=$(mount | while read -r _mdev _mon _mmp _mrest; do
        case "$_mdev" in /dev/*) [ "$_mmp" = "$efi_src" ] && { echo "$_mdev"; break; } ;; esac
    done)
fi
if [ -z "$mounted_esp" ]; then
    echo "raid-efi-sync.sh: cannot determine primary ESP for $efi_src" >&2
    exit 1
fi
run_awk() {
    if command -v awk >/dev/null 2>&1; then
        awk "$@"
    elif [ "$target_root" = "/target" ] && command -v in-target >/dev/null 2>&1; then
        in-target --pass-stdout awk "$@"
    elif [ "$target_root" != "/" ] && [ -d "$target_root/usr" ]; then
        chroot "$target_root" awk "$@"
    else
        return 1
    fi
}
run_target_cmd() {
    _rtc_cmd=$1
    shift
    if command -v "$_rtc_cmd" >/dev/null 2>&1; then
        "$_rtc_cmd" "$@"
    elif [ "$target_root" = "/target" ] && command -v in-target >/dev/null 2>&1; then
        in-target --pass-stdout "$_rtc_cmd" "$@"
    elif [ "$target_root" != "/" ] && [ -d "$target_root/usr" ]; then
        chroot "$target_root" "$_rtc_cmd" "$@"
    else
        return 1
    fi
}

run_blkid() {
    if [ "$target_root" = "/target" ] && command -v in-target >/dev/null 2>&1; then
        in-target --pass-stdout blkid "$@"
    elif [ "$target_root" != "/" ] && [ -d "$target_root/usr" ]; then
        chroot "$target_root" blkid "$@"
    elif command -v blkid >/dev/null 2>&1; then
        blkid "$@"
    else
        return 1
    fi
}

if [ -n "$mounted_esp" ]; then
    pk=$(run_target_cmd lsblk -rno PKNAME "$mounted_esp" 2>/dev/null | head -n1 || true)
    [ -n "$pk" ] && primary_disk=${pk##*/}
    if [ "$primary_disk" = "${1##*/}" ]; then
        base=${mounted_esp##*/}
        case "$base" in
            nvme*p[0-9]* | mmcblk*p[0-9]* | vd*p[0-9]* | loop*p[0-9]*) base=${base%p[0-9]*} ;;
            *) base=$(echo "$base" | sed 's/[0-9]*$//') ;;
        esac
        [ -n "$base" ] && primary_disk=$base
    fi
fi

find_esp_part() {
    _fep_d=$1
    _fep_p=""
    _fep_p=$(run_target_cmd lsblk -rno NAME,PARTTYPE "/dev/$_fep_d" 2>/dev/null |
        run_awk 'tolower($2)=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print $1; exit}')
    if [ -n "$_fep_p" ] && [ -b "/dev/$_fep_p" ]; then
        echo "/dev/$_fep_p"
        return 0
    fi
    _fep_p=$(run_target_cmd sfdisk -d "/dev/$_fep_d" 2>/dev/null |
        run_awk -F'[: ,=]+' 'tolower($0) ~ /type=c12a7328-f81f-11d2-ba4b-00a0c93ec93b/ {print $1; exit}')
    if [ -n "$_fep_p" ] && [ -b "$_fep_p" ]; then
        echo "$_fep_p"
        return 0
    fi
    for _fep_cand in /sys/block/"$_fep_d"/"$_fep_d"*; do
        [ -d "$_fep_cand" ] || continue
        _fep_dev="/dev/${_fep_cand##*/}"
        [ -b "$_fep_dev" ] || continue
        _fep_ptype=$(run_blkid -s PART_ENTRY_TYPE -o value "$_fep_dev" 2>/dev/null | tr 'A-F' 'a-f' || true)
        if [ "$_fep_ptype" = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]; then
            echo "$_fep_dev"
            return 0
        fi
    done
    return 1
}

run_efibootmgr() {
    if command -v efibootmgr >/dev/null 2>&1; then
        efibootmgr "$@"
    elif [ "$target_root" = "/target" ] && command -v in-target >/dev/null 2>&1; then
        in-target --pass-stdout efibootmgr "$@"
    elif [ "$target_root" != "/" ] && [ -d "$target_root/usr" ]; then
        chroot "$target_root" efibootmgr "$@"
    else
        return 1
    fi
}

mkfs_vfat() {
    if command -v mkfs.vfat >/dev/null 2>&1; then
        mkfs.vfat -F 32 "$1"
    elif command -v mkfs.fat >/dev/null 2>&1; then
        mkfs.fat -F 32 "$1"
    elif command -v mkdosfs >/dev/null 2>&1; then
        mkdosfs -F 32 "$1"
    elif [ "$target_root" = "/target" ] && command -v in-target >/dev/null 2>&1; then
        in-target mkfs.vfat -F 32 "$1"
    elif [ "$target_root" != "/" ]; then
        chroot "$target_root" mkfs.vfat -F 32 "$1"
    else
        return 1
    fi
}

if [ -f "$efi_src/EFI/$label_prefix/grubx64.efi" ] && [ ! -f "$efi_src/EFI/BOOT/BOOTX64.EFI" ]; then
    mkdir -p "$efi_src/EFI/BOOT" && cp "$efi_src/EFI/$label_prefix/grubx64.efi" "$efi_src/EFI/BOOT/BOOTX64.EFI" || true
elif [ -f "$efi_src/EFI/$label_prefix/grubaa64.efi" ] && [ ! -f "$efi_src/EFI/BOOT/BOOTAA64.EFI" ]; then
    mkdir -p "$efi_src/EFI/BOOT" && cp "$efi_src/EFI/$label_prefix/grubaa64.efi" "$efi_src/EFI/BOOT/BOOTAA64.EFI" || true
fi

detect_efi_loader() {
    for rel in \
        "EFI/$label_prefix/shimx64.efi" \
        "EFI/$label_prefix/shimaa64.efi" \
        "EFI/$label_prefix/grubx64.efi" \
        "EFI/$label_prefix/grubaa64.efi" \
        "EFI/GRUB/grubx64.efi" \
        "EFI/GRUB/grubaa64.efi" \
        "EFI/grub/grubx64.efi" \
        "EFI/grub/grubaa64.efi" \
        "EFI/systemd/systemd-bootx64.efi" \
        "EFI/systemd/systemd-bootaa64.efi" \
        "EFI/BOOT/BOOTX64.EFI" \
        "EFI/boot/bootx64.efi" \
        "EFI/BOOT/BOOTAA64.EFI" \
        "EFI/boot/bootaa64.efi"; do
        if [ -f "$efi_src/$rel" ]; then
            printf '\\%s' "$(printf '%s\n' "$rel" | tr '/' '\\')"
            return 0
        fi
    done
    found_efi=$(find "$efi_src" -maxdepth 3 -type f -iname '*.efi' 2>/dev/null | head -n1 || true)
    if [ -n "$found_efi" ]; then
        printf '\\%s' "$(printf '%s\n' "${found_efi#"${efi_src%/}/"}" | tr '/' '\\')"
        return 0
    fi
    return 1
}

loader=$(detect_efi_loader || true)
primary_bootnum=""
if run_efibootmgr >/dev/null 2>&1; then
    primary_bootnum=$(run_efibootmgr | run_awk -v lbl="$label_prefix" '
        /^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]\*?[[:space:]]/ {
            name=$0; sub(/^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]\*?[[:space:]]+/, "", name); sub(/\t.*/, "", name)
            l=tolower(lbl); n=tolower(name)
            if (n == l || (l == "nixos" && n == "linux boot manager") || ((l == "arch" || l == "gentoo" || l == "aosc") && n == "grub")) { print substr($1, 5, 4); exit }
        }')
fi

mnt_tmp=/tmp/raid-efi-sync-mnt
mkdir -p "$mnt_tmp"
sec_total=0
sec_files_ok=0
sec_nvram_fail=0

for sec in $all_disks; do
    sec_disk=${sec##*/}
    [ "$sec_disk" = "$primary_disk" ] && continue
    esp_dev=$(find_esp_part "$sec_disk" || true)
    [ -n "$esp_dev" ] && [ "$esp_dev" = "$mounted_esp" ] && continue
    sec_total=$((sec_total + 1))
    [ -n "$esp_dev" ] || { echo "raid-efi-sync.sh: no ESP on /dev/$sec_disk" >&2; continue; }
    if grep -Fq "$esp_dev " /proc/mounts 2>/dev/null; then
        echo "raid-efi-sync.sh: skipping mounted $esp_dev" >&2
        continue
    fi
    esp_uuid=$(run_blkid -s UUID -o value "$esp_dev" 2>/dev/null || run_blkid "$esp_dev" 2>/dev/null | sed -n 's/.*UUID="\([^"]*\)".*/\1/p' | head -n1 || true)
    if [ -n "$esp_uuid" ] && [ -r "${target_root%/}/etc/fstab" ] && grep -Fq "$esp_uuid" "${target_root%/}/etc/fstab"; then
        echo "raid-efi-sync.sh: skipping $esp_dev (UUID $esp_uuid in fstab)" >&2
        continue
    fi
    esp_type=$(run_blkid -s TYPE -o value "$esp_dev" 2>/dev/null || true)
    case "$esp_type" in
        linux_raid_member|LVM2_member|ext2|ext3|ext4|xfs|btrfs|swap)
            echo "raid-efi-sync.sh: refusing to format $esp_dev (TYPE=$esp_type)" >&2
            continue
            ;;
    esac
    umount "$esp_dev" 2>/dev/null || true
    mkfs_vfat "$esp_dev" >/dev/null || { echo "raid-efi-sync.sh: mkfs.vfat failed on $esp_dev" >&2; continue; }
    sync_ok=0
    if mount -t vfat "$esp_dev" "$mnt_tmp" 2>/dev/null || mount "$esp_dev" "$mnt_tmp"; then
        if cp -r "$efi_src/." "$mnt_tmp/"; then
            loader_rel=$(printf '%s\n' "$loader" | sed 's|^\\||' | tr '\\' '/')
            if [ -n "$loader_rel" ] && [ -s "$mnt_tmp/$loader_rel" ]; then
                sync_ok=1
            else
                echo "raid-efi-sync.sh: loader ${loader_rel:-<missing>} missing or empty after copy on $esp_dev" >&2
            fi
        else
            echo "raid-efi-sync.sh: copy failed on $esp_dev" >&2
        fi
        sync || sync_ok=0
        umount "$mnt_tmp" 2>/dev/null || { echo "raid-efi-sync.sh: umount failed on $esp_dev" >&2; sync_ok=0; }
    else
        echo "raid-efi-sync.sh: mount failed on $esp_dev" >&2
    fi
    if [ "$sync_ok" != 1 ]; then
        echo "raid-efi-sync.sh: [WARN] secondary EFI sync incomplete on /dev/$sec_disk ($esp_dev); skipping efibootmgr" >&2
        continue
    fi
    sec_files_ok=$((sec_files_ok + 1))
    if [ -n "$loader" ] && run_efibootmgr >/dev/null 2>&1; then
        sec_label="${label_prefix}-${sec_disk}"
        part_num=$(echo "$esp_dev" | grep -Eo '[0-9]+$' || echo 1)
        for old_num in $(run_efibootmgr | run_awk -v lbl="$sec_label" '
            /^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]\*?[[:space:]]/ {
                name=$0; sub(/^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]\*?[[:space:]]+/, "", name); sub(/\t.*/, "", name)
                if (tolower(name) == tolower(lbl)) print substr($1, 5, 4)
            }'); do
            run_efibootmgr -b "$old_num" -B >/dev/null 2>&1 || true
        done
        if ! run_efibootmgr -c -d "/dev/$sec_disk" -p "$part_num" -L "$sec_label" -l "$loader"; then
            echo "raid-efi-sync.sh: [WARN] efibootmgr -c failed on /dev/$sec_disk" >&2
            sec_nvram_fail=$((sec_nvram_fail + 1))
        fi
    else
        echo "raid-efi-sync.sh: [WARN] efibootmgr unavailable; files synced on /dev/$sec_disk without NVRAM entry" >&2
    fi
done

rmdir "$mnt_tmp" 2>/dev/null || true

if [ -n "$primary_bootnum" ] && run_efibootmgr >/dev/null 2>&1; then
    cur_order=$(run_efibootmgr | run_awk -F': ' '/^BootOrder:/{print $2; exit}' | tr -d ' \r')
    if [ -n "$cur_order" ]; then
        rest=$(echo "$cur_order" | tr ',' '\n' | grep -vi "^${primary_bootnum}$" | run_awk 'NF{s=(s?s","$1:$1)}END{print s}')
        [ -n "$rest" ] && new_order="${primary_bootnum},${rest}" || new_order="$primary_bootnum"
        run_efibootmgr -o "$new_order" >/dev/null 2>&1 || true
    fi
fi

if [ "$sec_total" -gt 0 ] && [ "$sec_files_ok" -lt "$sec_total" ]; then
    echo "raid-efi-sync.sh: [ERROR] Secondary EFI file sync succeeded on $sec_files_ok/$sec_total disk(s); UEFI redundancy is incomplete!" >&2
    exit 1
fi
if [ "$sec_nvram_fail" -gt 0 ]; then
    echo "raid-efi-sync.sh: [WARN] NVRAM entry registration failed on $sec_nvram_fail/$sec_total secondary disk(s)." >&2
fi

exit 0

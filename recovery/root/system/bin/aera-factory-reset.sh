#!/system/bin/sh
# Factory reset for r8q: erase userdata for real, make /metadata and /cache
# afresh, and clear the bootloader command block.
#
#   aera-factory-reset.sh --now    erase now
#   aera-factory-reset.sh mark     record the request for the next boot
#   aera-factory-reset.sh take     run a recorded request (boot, before crypto)
#
# A wipe only counts when it can be proved. The erase discards userdata and then
# writes a megabyte of zeros over its start, reads that start back, and repeats
# with 64 MiB if a filesystem is still there; a discard that the storage quietly
# ignores therefore cannot pass as a wipe. /metadata and /cache are made afresh
# and probed, /misc is cleared, and every step lands in /persist so a reset that
# only half happened is visible instead of being reported as done.
#
# The request is recorded on /persist, not on /metadata: the reset recreates
# /metadata, and a marker kept there dies with the very step it was meant to
# trigger. /persist is a partition of its own that survives a wipe, which is
# also where the record of the last reset is kept.
#
# Userdata is opened through dm-default-key while metadata encryption is live.
# The mapping has to go before the erase can mean anything: an erase through the
# mapping is an erase of a mapper that is about to be thrown away, and the raw
# partition keeps its filesystem and every old FBE key with it.

BYNAME=/dev/block/by-name
MNT=/mnt/vendor/persist
MARKER=$MNT/aera-format-pending
RECORD=$MNT/aera-format.log

log() {
    echo "aera-factory: $*" > /dev/kmsg 2>/dev/null
    if [ -d "$MNT" ]; then
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$RECORD" 2>/dev/null
    fi
}

fail() {
    log "FAILED: $*"
    exit 1
}

persist_ready() {
    [ -d "$MNT" ] || mkdir -p "$MNT"
    grep -q " $MNT " /proc/mounts && return 0
    mount -t ext4 -o rw "$BYNAME/persist" "$MNT" 2>/dev/null && return 0
    mount -t ext4 -o ro "$BYNAME/persist" "$MNT" 2>/dev/null && return 0
    return 1
}

# Everything that can hold userdata open has to be gone first, or the erase
# writes into a mapping that is discarded with it.
release_data() {
    _targets="$(awk '$2 == "/data" || $2 ~ /^\/data\// || $2 ~ /^\/mnt\/user/ ||
                      $2 ~ /^\/storage\/emulated/ || $2 ~ /^\/mnt\/runtime/ ||
                      $2 == "/sdcard" {print $2}' /proc/mounts | sort -r)"
    for _t in $_targets; do
        umount "$_t" 2>/dev/null || umount -l "$_t" 2>/dev/null
    done
    umount "$BYNAME/userdata" 2>/dev/null
    umount /data 2>/dev/null || umount -l /data 2>/dev/null
    # The mapper named userdata is the metadata-encryption layer over the
    # partition. While it exists, a read of the partition is a read of
    # ciphertext and a readback cannot prove anything.
    _i=0
    while dmsetup info userdata >/dev/null 2>&1 && [ "$_i" -lt 20 ]; do
        dmsetup remove userdata 2>/dev/null || sleep 0.2
        _i=$((_i + 1))
    done
    if dmsetup info userdata >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

# The filesystem on a partition, by name, as the recovery's own tools report
# it. toybox carries no blkid and the recovery's is busybox's, so the magic at
# the offsets both filesystems put theirs is read directly when it is missing:
# f2fs at 1024, ext4's superblock at 1024 into its block of 1024.
probe_type() {
    _out=$(busybox blkid "$1" 2>/dev/null)
    if [ -n "$_out" ]; then
        echo "$_out" | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p'
        return 0
    fi
    _f2fs=$(dd if="$1" bs=1 skip=1024 count=4 2>/dev/null | od -A n -t x1 | tr -d ' \n')
    [ "$_f2fs" = "1020f5f2" ] && { echo f2fs; return 0; }
    _ext=$(dd if="$1" bs=1 skip=1080 count=2 2>/dev/null | od -A n -t x1 | tr -d ' \n')
    [ "$_ext" = "53ef" ] && { echo ext4; return 0; }
    return 1
}

# True when the partition still carries something a filesystem would sit on.
has_filesystem() {
    _t=$(probe_type "$1")
    [ -n "$_t" ]
}

zero_head() {
    # $1 device, $2 bytes of the start to write over
    dd if=/dev/zero of="$1" bs=1M count="$2" 2>/dev/null
}

erase_userdata() {
    _dev=$BYNAME/userdata
    [ -b "$_dev" ] || fail "no userdata partition"
    case $1 in
        discard)
            # Secure discard first (it clears spare blocks too), then a plain
            # one; whichever the storage offers, the zeros below still go down.
            blkdiscard -s "$_dev" 2>/dev/null || blkdiscard "$_dev" 2>/dev/null
            sync
            ;;
    esac
    zero_head "$_dev" 1 || fail "cannot write zeros over userdata"
    sync
    if has_filesystem "$_dev"; then
        log "a filesystem is still visible; writing 64 MiB of zeros over it"
        zero_head "$_dev" 64 || fail "cannot write zeros over userdata"
        sync
    fi
    # What at-rest content can prove here is limited: on a phone whose userdata
    # is written through dm-default-key, the partition holds ciphertext and a
    # filesystem probe reports nothing before the wipe as well. So the reset
    # proves the two things that decide the outcome: the start reads back as
    # the zeros just written (vold cannot find a filesystem to reuse) and the
    # key the old bytes were encrypted under is gone (see key_destroyed).
    # Count the bytes that are not zero: od collapses a repeated line into a
    # single "*", so its output cannot be scanned for a stray digit.
    _read=$(dd if="$_dev" bs=4096 count=1 2>/dev/null | wc -c)
    [ "$_read" = 4096 ] || fail "userdata could not be read back"
    _nonzero=$(dd if="$_dev" bs=4096 count=1 2>/dev/null | tr -d '\000' | wc -c)
    [ "$_nonzero" = 0 ] || fail "$_nonzero bytes of old content survived at the start of userdata"
    log "userdata start zeroed and read back; nothing is left for vold to mount"
}

# The metadata encryption key lives in /metadata. Recreating that filesystem is
# what makes every old byte on userdata unrecoverable, whether or not the
# discard below it had any effect.
key_destroyed() {
    _key=$BYNAME/metadata
    umount /metadata 2>/dev/null
    mount -t ext4 -o ro "$_key" /mnt/metadata-check 2>/dev/null || return 1
    if [ -e /mnt/metadata-check/vold/metadata_encryption/key/encrypted_key ]; then
        umount /mnt/metadata-check 2>/dev/null
        return 1
    fi
    umount /mnt/metadata-check 2>/dev/null
    return 0
}

make_fresh() {
    # $1 device, $2 label, $3 filesystem
    _dev=$1
    [ -b "$_dev" ] || fail "no $3 partition at $_dev"
    umount "$_dev" 2>/dev/null
    case $3 in
        ext4)
            mke2fs -t ext4 -F -b 4096 -I 512 -L "$2" "$_dev" >/dev/null 2>&1 ||
                fail "cannot make $2 afresh"
            ;;
        *) fail "no recipe for $3 on $2" ;;
    esac
    [ "$(probe_type "$_dev")" = ext4 ] ||
        fail "$2 does not probe as ext4 after the format"
    sync
    log "$2 made afresh (ext4)"
}

# The ROM does not format userdata itself. r8q's data entry carries no
# "formattable" flag, and the One UI ROM that ships for this phone stops at
# first-stage init instead of making a filesystem there, so a reset that only
# empties the partition leaves a phone that never boots. The filesystem is made
# here, plain, exactly as the recovery's own format does; with the key gone from
# /metadata the system encrypts that filesystem in place the way it encrypted
# the one OrangeFox made before this phone ever ran a custom ROM.
make_data_fs() {
    _dev=$BYNAME/userdata
    # No size is passed on purpose. The recovery's shell does its arithmetic 32
    # bits wide, so a 115 GB partition divided into blocks lands on a negative
    # number; make_f2fs measures the device itself when it is given none.
    /system/bin/make_f2fs -g android -O project_quota,extra_attr "$_dev" \
        >/dev/null 2>&1 ||
        fail "cannot make the f2fs filesystem on userdata"
    sync
    [ "$(probe_type "$_dev")" = f2fs ] ||
        fail "userdata does not probe as f2fs after the format"
    log "userdata made afresh as f2fs for the ROM to encrypt in place"
}

clear_misc() {
    # The bootloader reads its command block from the start of /misc. A reset
    # that leaves one behind can make the next boot land back in recovery.
    dd if=/dev/zero of="$BYNAME/misc" bs=1024 count=1 2>/dev/null ||
        fail "cannot clear the bootloader command block"
    sync
    log "/misc command block cleared"
}

reset() {
    persist_ready
    log "factory reset starting"
    release_data || fail "userdata is still mapped; the wipe cannot be proved"
    erase_userdata discard
    make_fresh "$BYNAME/metadata" metadata ext4
    mkdir -p /mnt/metadata-check
    key_destroyed || fail "/metadata still holds the metadata encryption key"
    log "/metadata recreated: the old metadata encryption key is gone"
    make_data_fs
    make_fresh "$BYNAME/cache" cache ext4
    clear_misc
    [ -f "$MARKER" ] && rm -f "$MARKER"
    sync
    log "factory reset complete"
    return 0
}

case "$1" in
    --now|now)
        persist_ready
        reset
        ;;
    mark)
        persist_ready && : > "$MARKER" || fail "cannot record the reset on /persist"
        sync
        log "factory reset recorded for the next boot"
        ;;
    take)
        persist_ready
        if [ ! -f "$MARKER" ]; then
            exit 1
        fi
        reset
        ;;
    *)
        echo "usage: $0 --now|mark|take" >&2
        exit 2
        ;;
esac

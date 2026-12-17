#!/system/bin/sh
# Factory reset for r8q: erase userdata for real, make /metadata and /cache
# afresh, and clear the bootloader command block.
#
#   aera-factory-reset.sh --now    erase now
#   aera-factory-reset.sh mark     record the request for the next boot
#   aera-factory-reset.sh take     run a recorded request (boot, before crypto)
#
# Exit codes, so a caller can tell the outcomes apart:
#   0  the reset completed and was recorded
#   1  the reset failed after userdata was destroyed: nothing may map /data
#   2  bad usage
#   3  no request was recorded, nothing to do
#   4  /persist is not usable, so a recorded request cannot be read or kept
#   5  the reset failed before userdata was touched: the phone is intact
#   6  userdata was reset and the phone boots, but a later step of the reset failed
#
# A wipe only counts when it can be proved. The erase discards userdata, writes a
# megabyte of zeros over its start and reads that start back; the filesystem is
# made as part of the erase and has to mount, so the reset never leaves a
# partition with nothing on it; /metadata is recreated and has to mount with no
# encryption key in it; /misc has its command block cleared. Every step lands in
# /persist, so a reset that only half happened is visible instead of being
# reported as done.
#
# The request is recorded on /persist, not on /metadata: the reset recreates
# /metadata, and a marker kept there dies with the very step it was meant to
# trigger. /persist is a partition of its own that survives a wipe.
#
# Userdata is opened through dm-default-key while metadata encryption is live.
# The mapping has to go before the erase can mean anything: an erase through the
# mapping is an erase of a mapper that is about to be thrown away, and the raw
# partition keeps its filesystem and every old FBE key with it.

BYNAME=/dev/block/by-name
MNT=/mnt/vendor/persist
MARKER=$MNT/aera-format-pending
GAVEUP=$MNT/aera-format-gaveup
# A request that failed twice without destroying anything. A separate name, because
# a give-up must stop the crypto chain and this one must not: userdata is intact.
BLOCKED=$MNT/aera-format-blocked
RECORD=$MNT/aera-format.log

# The build that wrote a request. A marker left by another build is a leftover -
# the recovery was reflashed, or the deferred reboot never happened - and it must
# not wipe userdata weeks later, so it is discarded instead.
BUILD="$(getprop ro.build.date.utc_aera)"

# How much of userdata has already been destroyed:
#   1  nothing. A failure leaves the phone exactly as it was.
#   2  the discard has started. A failure leaves userdata without a filesystem,
#      so the caller must not map it and the request is kept for one retry.
phase=1

log() {
    echo "aera-factory: $*" > /dev/kmsg 2>/dev/null
    grep -q " $MNT " /proc/mounts || return 0
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$RECORD" 2>/dev/null && return 0
    echo "aera-factory: cannot append to $RECORD" > /dev/kmsg 2>/dev/null
}

# /persist is unusable, so a recorded request cannot be read or kept. A separate
# code, because "nothing was ever asked for" and "the request cannot be read" must
# not look the same to the caller that decides whether to map userdata.
persist_fail() {
    log "FAILED: $*"
    echo "aera-factory: FAILED: $*" >&2
    # The recovery log is the one place a person can see this; /dev/kmsg is not.
    echo "E:aera-factory::FAILED: $*" >> /tmp/recovery.log 2>/dev/null
    exit 4
}

# The request on /persist says how it may be retried: "request" is what the app
# writes, "attempt" is written the moment a reset starts destroying anything, and
# "retry <n>" is what a failure leaves behind. The count is what stops a reset that
# keeps failing from wiping userdata on every boot.
marker_kind() {
    awk 'NR == 1 {print $1}' "$MARKER" 2>/dev/null
}

marker_attempts() {
    _n=$(awk 'NR == 1 {print $2}' "$MARKER" 2>/dev/null)
    # Two digits at most: this shell does its arithmetic 32 bits wide, so a huge
    # number would wrap negative and "bounded to two attempts" would stop holding.
    case $_n in
        ''|*[!0-9]*) echo 0 ;;
        *) [ "${#_n}" -le 2 ] && echo "$_n" || echo 99 ;;
    esac
}

marker_build() {
    awk 'NR == 1 {print $4}' "$MARKER" 2>/dev/null
}

write_marker() {
    # Written beside the marker and renamed into place: a power cut during the
    # write must not leave a partial file that a later boot reads as a request.
    _wm=$(printf '%s %s %s %s' "$1" "${2:-0}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$BUILD")
    printf '%s\n' "$_wm" > "$MARKER.new" 2>/dev/null && sync &&
        mv -f "$MARKER.new" "$MARKER" 2>/dev/null && return 0
    # Out of room or read-only: the log gives way to the marker, never the reverse.
    # Renaming it frees nothing - both names sit on the same filesystem - so it is
    # emptied instead.
    [ -f "$RECORD" ] && { : > "$RECORD" 2>/dev/null; sync; }
    printf '%s\n' "$_wm" > "$MARKER.new" 2>/dev/null && sync &&
        mv -f "$MARKER.new" "$MARKER" 2>/dev/null
}

fail() {
    log "FAILED: $*"
    echo "aera-factory: FAILED: $*" >&2
    # A request that is recorded is bounded: a failure that repeats is not
    # transient, and a phone that wipes its userdata on every boot would be worse
    # than one waiting for Format Data to be pressed again. The record of the
    # intent is kept under another name instead of being deleted, so a phone left
    # without a filesystem still says why.
    if [ -f "$MARKER" ] && grep -q " $MNT " /proc/mounts; then
        # The count is carried in the marker whatever its kind: reset() rewrites it
        # as "attempt <n>" before destroying anything, and counting from zero there
        # would let a reset that keeps failing wipe userdata on every boot for ever.
        # A failure before the discard counts too: an unbounded retry is no better
        # for being harmless, and it never reaches a state a person can see.
        _tries=$(marker_attempts)
        _tries=$((_tries + 1))
        if [ "$_tries" -ge 2 ]; then
            if [ "$phase" = 1 ]; then
                # Nothing was destroyed, so this must not stop the crypto chain:
                # only the request is beyond repair, and the data is intact.
                mv -f "$MARKER" "$BLOCKED" 2>/dev/null
                log "the reset failed twice before touching userdata; userdata is intact"
                echo "aera-factory: the recorded reset keeps failing before it touches userdata" >&2
            elif [ "$phase" = 2 ]; then
                mv -f "$MARKER" "$GAVEUP" 2>/dev/null
                log "the reset failed twice; a manual Format Data is required now"
                echo "aera-factory: the reset failed twice; use Format Data" >&2
            else
                # Nothing left to give up on: userdata is coherent and only /cache or
                # /misc is behind. Another wipe would be destruction for a step that
                # does not need one.
                log "userdata is coherent; only the last steps of the reset keep failing"
            fi
        else
            # The kind follows the phase, because the next boot decides from it:
            # "request" means nothing was destroyed, "retry" that the discard
            # started, "coherent" that only the last steps are left.
            _kept=0
            case $phase in
                1) write_marker request "$_tries" && _kept=1 ;;
                2) write_marker retry "$_tries" && _kept=1 ;;
                *) write_marker coherent 0 && _kept=1 ;;
            esac
            if [ "$_kept" = 1 ]; then
                sync
                log "the request is kept for one more attempt (attempt $_tries)"
            else
                log "cannot update the request on /persist"
            fi
        fi
    fi
    # The code says how much of userdata is gone, because the caller decides from
    # it: 1 stops the crypto chain (there may be no filesystem to map), 6 says the
    # phone is coherent and only a later step failed, 5 says nothing was destroyed.
    case $phase in
        2) exit 1 ;;
        3) exit 6 ;;
        *) exit 5 ;;
    esac
}

# /persist has to be mounted *and* writable: the record is the proof that a reset
# ran, and a mount that silently refuses writes turns a documented wipe into an
# undocumented one. A probe write is the only honest test, because as root the -w
# test passes even on a read-only mount.
persist_ready() {
    if ! grep -q " $MNT " /proc/mounts; then
        mkdir -p "$MNT"
        mount -t ext4 -o rw "$BYNAME/persist" "$MNT" 2>/dev/null ||
            mount -t ext4 -o ro "$BYNAME/persist" "$MNT" 2>/dev/null
    fi
    mount -o remount,rw "$MNT" 2>/dev/null
    _probe=$MNT/.aera-write-probe
    if ! : > "$_probe" 2>/dev/null && [ -f "$RECORD" ]; then
        # Out of room. The record is the only file this script owns, and losing old
        # lines is better than losing the proof of this reset, so it is emptied
        # rather than renamed: a rename frees no blocks on the same filesystem.
        : > "$RECORD" 2>/dev/null && sync &&
            echo "aera-factory: /persist was full; the record was emptied" \
                > /dev/kmsg 2>/dev/null
    fi
    if : > "$_probe" 2>/dev/null; then
        rm -f "$_probe"
        return 0
    fi
    # Leave no empty directory standing in for the partition: a stray directory
    # invites exactly the mistake this function exists to prevent.
    umount "$MNT" 2>/dev/null
    return 1
}

# The processes that have a partition mounted, in their own namespace or in this
# one. A mount in another process's namespace keeps the block device in use even
# after this namespace has let go, and the kernel then refuses the exclusive open
# that make_f2fs needs, saying only "In use by the system!". The WLAN bring-up is
# what does this to userdata: its daemons are started with /data visible and keep
# it mounted after the recovery has unmounted it, and a wipe that ran into it used
# to zero userdata's superblock under a live mount and then stop at the format.
device_holders() {
    # $1 device, $2 its mount point when it has one.
    # /proc/mounts names the real node (/dev/block/sda36), never the by-name
    # symlink the scripts use, so both sides are resolved before they are compared;
    # comparing the two directly never matched, and the proof passed while the
    # partition was mounted.
    # One pass over every process's mount table: a recovery has hundreds of them,
    # and a fork per process would make the check slow enough to be skipped.
    _hdev=$(readlink -f "$1" 2>/dev/null)
    awk -v real="$_hdev" -v byname="$1" -v mp="${2:-}" '
        (real != "" && $1 == real) || $1 == byname || (mp != "" && $2 == mp) {
            if (!(FILENAME in seen)) {
                seen[FILENAME] = 1
                print FILENAME
            }
        }' /proc/[0-9]*/mounts 2>/dev/null |
        sed -e 's|^/proc/||' -e 's|/mounts$||' | sort -un
}

data_holders() {
    device_holders "$BYNAME/userdata" /data
}

# "412 process(es), starting at pid 1 2 3" for a holder list. The record line has to
# stay short and still name something to look at; counting the pid list with wc -l
# said one however many there were, because they are printed on a single line.
holder_note() {
    _hn=$(printf '%s\n' "$1" | grep -c . 2>/dev/null)
    case $_hn in
        ''|*[!0-9]*) _hn=0 ;;
    esac
    echo "$_hn process(es), starting at pid $(printf '%s\n' "$1" | head -3 | tr '\n' ' ')"
}

# Everything that can hold userdata open has to be gone first, or the erase writes
# into a mapping that is discarded with it. This fails closed: without dmsetup the
# script cannot tell whether the mapping is still there, and "probably gone" is not
# good enough for a wipe that is supposed to be provable.
release_data() {
    _dm=$(command -v dmsetup 2>/dev/null)
    [ -n "$_dm" ] || _dm=/sbin/dmsetup
    # The prebuilt ships 0755 and AERA_A16.sh chmods it, but an image that lost the
    # bit would otherwise make every wipe refuse; the ramdisk is ours and writable.
    [ -f "$_dm" ] && [ ! -x "$_dm" ] && chmod 0755 "$_dm" 2>/dev/null
    if [ ! -x "$_dm" ]; then
        # Without the tool, "nothing is mapped" can only be shown by the node being
        # absent. Anything else must not be erased through.
        if [ -e /dev/block/mapper/userdata ] || [ -e /dev/mapper/userdata ]; then
            fail "dmsetup is missing and a userdata mapping exists"
        fi
    fi
    _targets="$(awk '$2 == "/data" || $2 ~ /^\/data\// || $2 ~ /^\/mnt\/user/ ||
                      $2 ~ /^\/storage\/emulated/ || $2 ~ /^\/mnt\/runtime/ ||
                      $2 == "/sdcard" || $2 == "/mnt/data-check" ||
                      $2 == "/mnt/metadata-check" {print $2}' /proc/mounts | sort -r)"
    for _t in $_targets; do
        umount "$_t" 2>/dev/null || umount -l "$_t" 2>/dev/null
    done
    umount "$BYNAME/userdata" 2>/dev/null
    umount /data 2>/dev/null || umount -l /data 2>/dev/null
    # The mapper named userdata is the metadata-encryption layer over the
    # partition. While it exists, a read of the partition is a read of ciphertext
    # and a readback cannot prove anything.
    _i=0
    while "$_dm" info userdata >/dev/null 2>&1 && [ "$_i" -lt 20 ]; do
        "$_dm" remove userdata 2>/dev/null || sleep 0.2
        _i=$((_i + 1))
    done
    [ -x "$_dm" ] && "$_dm" info userdata >/dev/null 2>&1 && return 1
    # A mount that survived the loop would be written through by dd and make_f2fs.
    # Our own namespace is not the whole story: the daemons have their own, and a
    # device that is mounted there cannot be formatted either. They are stopped
    # here rather than left to fail the erase: none of them outlives the reset, and
    # the alternative is a wipe that destroys the superblock and stops.
    _left=$(data_holders)
    if [ -n "$_left" ]; then
        for _svc in wpa_supplicant cnss-daemon macloader qrtr-ns; do
            setprop ctl.stop "$_svc" 2>/dev/null
        done
        _i=0
        while [ -n "$_left" ] && [ "$_i" -lt 30 ]; do
            sleep 0.2
            _i=$((_i + 1))
            _left=$(data_holders)
        done
        if [ -n "$_left" ]; then
            log "userdata is still mounted by $(holder_note "$_left")"
            return 1
        fi
        log "stopped the services that held userdata mounted"
    fi
    return 0
}

# The filesystem on a partition, by name, as the recovery's own tools report it.
# toybox carries no blkid and the recovery's is busybox's, so the magic at the
# offsets both filesystems put theirs is read directly when it is missing: f2fs at
# 1024, ext4's superblock at 1024 into its block of 1024.
probe_type() {
    _out=$(busybox blkid "$1" 2>/dev/null)
    if [ -n "$_out" ]; then
        _type=$(echo "$_out" | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p')
        # blkid can answer without a TYPE: that is "could not tell", not "empty".
        [ -n "$_type" ] && { echo "$_type"; return 0; }
    fi
    _f2fs=$(dd if="$1" bs=1 skip=1024 count=4 2>/dev/null | od -A n -t x1 | tr -d ' \n')
    [ "$_f2fs" = "1020f5f2" ] && { echo f2fs; return 0; }
    _ext=$(dd if="$1" bs=1 skip=1080 count=2 2>/dev/null | od -A n -t x1 | tr -d ' \n')
    [ "$_ext" = "53ef" ] && { echo ext4; return 0; }
    return 1
}

zero_head() {
    # $1 device, $2 bytes of the start to write over
    dd if=/dev/zero of="$1" bs=1M count="$2" 2>/dev/null
}

erase_userdata() {
    _edev=$BYNAME/userdata
    [ -b "$_edev" ] || fail "no userdata partition"
    _etype=$(probe_type "$_edev")
    _ebefore=$(dd if="$_edev" bs=4096 count=1 2>/dev/null | cksum)
    # Only now, with the partition present and probed, does anything get destroyed:
    # a missing userdata node above must still report "nothing was touched".
    # The release is a second old by now and a storage event can mount userdata
    # again, so the one condition that makes the erase unprovable is checked here
    # too, while nothing has been written yet.
    _eholders=$(data_holders)
    [ -z "$_eholders" ] ||
        fail "userdata is in use by $(holder_note "$_eholders"); nothing was erased"
    phase=2
    case $1 in
        discard)
            # Secure discard first (it clears spare blocks too), then a plain one;
            # whichever the storage offers, the zeros below still go down.
            blkdiscard -s "$_edev" 2>/dev/null || blkdiscard "$_edev" 2>/dev/null
            sync
            ;;
    esac
    # Sampled between the discard and the zeros, so this comparison is about the
    # discard and nothing else. It is recorded, not enforced: a reset run twice, or
    # a retry after a reset that died here, finds a start that already reads as
    # zeros, and a hard failure then would make the retry impossible.
    _ediscard=$(dd if="$_edev" bs=4096 count=1 2>/dev/null | cksum)
    if [ -n "$_ebefore" ] && [ "$_ebefore" != "$_ediscard" ]; then
        log "the discard changed the start of userdata"
    else
        log "the discard left the start of userdata as it was; the zeros below are what decide it"
    fi
    zero_head "$_edev" 1 || fail "cannot write zeros over userdata"
    sync
    # Count the bytes that are not zero: od collapses a repeated line into a single
    # "*", so its output cannot be scanned for a stray digit. The read comes back
    # through the page cache, so it proves the write was accepted, not that the
    # flash cells are clear; what makes old userdata unrecoverable is the discard
    # plus the metadata key being gone, not this.
    _eread=$(dd if="$_edev" bs=4096 count=1 2>/dev/null | wc -c | tr -d ' \t')
    [ "$_eread" = 4096 ] || fail "userdata could not be read back"
    _enonzero=$(dd if="$_edev" bs=4096 count=1 2>/dev/null | tr -d '\000' | wc -c | tr -d ' \t')
    [ "$_enonzero" = 0 ] ||
        fail "$_enonzero bytes of old content survived at the start of userdata"
    log "userdata start zeroed and read back (it carried ${_etype:-no filesystem})"
}

# What /metadata holds right now: 0 the metadata encryption key is there, 1 it is
# absent, 2 the partition could not be read. Only 2 means something went wrong with
# the mount, which is why the caller reacts to the codes instead of a yes/no.
metadata_key() {
    # The check mount is cleared first: left behind by an aborted run, it makes the
    # mount below fail with EBUSY, which would then be reported as "the key is
    # still there" and cost a second wipe to re-prove something that was already
    # true.
    umount /mnt/metadata-check 2>/dev/null
    umount /metadata 2>/dev/null
    # The mount point has to exist: mounting onto a path that is not there fails
    # with ENOENT, which would be reported as a broken /metadata and cost a retry.
    mkdir -p /mnt/metadata-check
    mount -t ext4 -o ro "$BYNAME/metadata" /mnt/metadata-check 2>/dev/null || return 2
    if [ -e /mnt/metadata-check/vold/metadata_encryption/key/encrypted_key ]; then
        _mkstate=0
    else
        _mkstate=1
    fi
    umount /mnt/metadata-check 2>/dev/null
    return $_mkstate
}

make_fresh() {
    # $1 device, $2 label, $3 filesystem
    _fdev=$1
    [ -b "$_fdev" ] || fail "no $3 partition at $_fdev"
    # Both the device and the mount point: the filesystem may be mounted through a
    # mapper, in which case unmounting the device path alone leaves it in use and
    # mke2fs -F writes under a live mount.
    case $2 in
        metadata) umount /metadata 2>/dev/null ;;
        cache) umount /cache 2>/dev/null ;;
    esac
    umount "$_fdev" 2>/dev/null
    # mke2fs -F will happily write a fresh superblock under a live mount, and the
    # probe below then reads the new superblock through the page cache while the
    # mounted filesystem keeps serving the old contents. Release the mount first -
    # the recovery keeps /cache mounted, and that is not a reason to refuse - and
    # give up only when it will not go.
    umount "/$2" 2>/dev/null || umount -l "/$2" 2>/dev/null
    _fholders=$(device_holders "$_fdev" "/$2")
    [ -z "$_fholders" ] ||
        fail "$2 is still mounted by $(holder_note "$_fholders"); refusing to format under it"
    case $3 in
        ext4)
            # Its output is kept: the reason a format is refused is the only thing
            # that says what to release, and throwing it away leaves the record with
            # a failure and nothing behind it.
            if ! _mkfs=$(mke2fs -t ext4 -F -b 4096 -I 512 -L "$2" "$_fdev" 2>&1); then
                fail "cannot make $2 afresh: $(echo "$_mkfs" | tr '\n' ' ' | cut -c1-200)"
            fi
            ;;
        *) fail "no recipe for $3 on $2" ;;
    esac
    [ "$(probe_type "$_fdev")" = ext4 ] ||
        fail "$2 does not probe as ext4 after the format"
    sync
    log "$2 made afresh (ext4)"
}

# The ROM does not format userdata itself. r8q's data entry carries no "formattable"
# flag, and the One UI ROM that ships for this phone stops at first-stage init
# instead of making a filesystem there, so a reset that only empties the partition
# leaves a phone that never boots. The filesystem is made here, plain, exactly as
# the recovery's own format does; with the key gone from /metadata the system
# encrypts that filesystem in place.
#
# It is part of the erase, not a step after it: a reset that zeroes userdata and
# then fails to make a filesystem leaves a phone that cannot boot, so the result has
# to mount here before the reset may go on to anything else.
make_data_fs() {
    _ddev=$BYNAME/userdata
    # No size is passed on purpose. The recovery's shell does its arithmetic 32 bits
    # wide, so a 115 GB partition divided into blocks lands on a negative number;
    # make_f2fs measures the device itself when it is given none.
    #
    # Its output is kept: the reason a format is refused is the only thing that says
    # what to release or repair, and throwing it away left "cannot make the f2fs
    # filesystem" with nothing behind it in the record.
    if ! _mf2fs=$(/system/bin/make_f2fs -g android -O project_quota,extra_attr "$_ddev" 2>&1); then
        fail "cannot make the f2fs filesystem on userdata: $(echo "$_mf2fs" | tr '\n' ' ' | cut -c1-200)"
    fi
    sync
    [ "$(probe_type "$_ddev")" = f2fs ] ||
        fail "userdata does not probe as f2fs after the format"
    # A superblock that probes is not a filesystem that mounts. Mount it once,
    # read-only, so the reset never reports a wipe that leaves the phone without a
    # usable partition.
    umount /mnt/data-check 2>/dev/null
    mkdir -p /mnt/data-check
    mount -t f2fs -o ro "$_ddev" /mnt/data-check 2>/dev/null ||
        fail "the new f2fs filesystem does not mount"
    umount /mnt/data-check 2>/dev/null || umount -l /mnt/data-check 2>/dev/null
    log "userdata made afresh as f2fs for the ROM to encrypt in place, and it mounts"
}

clear_misc() {
    # The bootloader reads its command block from the start of /misc. A reset that
    # leaves one behind can make the next boot land back in recovery.
    dd if=/dev/zero of="$BYNAME/misc" bs=1024 count=1 2>/dev/null ||
        fail "cannot clear the bootloader command block"
    sync
    log "/misc command block cleared"
}

# Everything the reset needs has to exist before anything is destroyed. A missing
# tool used to be discovered after userdata was already zeroed, which is the worst
# possible moment to find out.
preflight() {
    for _pd in userdata metadata cache misc; do
        [ -b "$BYNAME/$_pd" ] || fail "no $_pd partition"
    done
    # These two decide whether the phone can boot afterwards, so their absence is
    # fatal before the erase.
    [ -x /system/bin/make_f2fs ] || fail "make_f2fs is missing from this ramdisk"
    command -v mke2fs >/dev/null 2>&1 || fail "mke2fs is missing from this ramdisk"
    # These only make the wipe weaker or unprovable, so they are said out loud
    # instead of stopping a reset the user asked for.
    for _pc in blkdiscard dmsetup awk cksum; do
        command -v "$_pc" >/dev/null 2>&1 ||
            log "$_pc is missing; the wipe will be weaker than it could be"
    done
}

# The last steps of a reset. They are kept apart from reset() because the state
# that comes before them - userdata and /metadata coherent - is recorded in the
# marker: a power cut here must finish these, not discard an already wiped
# userdata a second time.
finish_reset() {
    phase=3
    make_fresh "$BYNAME/cache" cache ext4
    clear_misc
    sync
    rm -f "$MARKER" "$GAVEUP" 2>/dev/null
    if [ -f "$MARKER" ]; then
        # A request left behind means the next boot wipes the userdata this run just
        # created, with nobody asking. An emptied marker is discarded by take(), so
        # truncating is a safe last resort where deleting failed.
        : > "$MARKER" 2>/dev/null
        [ -s "$MARKER" ] &&
            fail "the request could not be cleared from /persist"
        log "the request file could not be removed; emptied it instead"
    fi
    log "factory reset complete"
    return 0
}

reset() {
    log "factory reset starting"
    preflight
    release_data || fail "userdata is still mapped or mounted; the wipe cannot be proved"
    # Record the intent before anything is destroyed, carrying the attempt count the
    # last failure left. A power cut or a dead battery between the discard and the
    # filesystem leaves userdata with nothing on it, and only a recorded request can
    # make the next boot rebuild it: a fail() that never runs cannot write one.
    write_marker attempt "$(marker_attempts)" ||
        fail "cannot record the attempt on /persist; nothing was destroyed"
    sync
    erase_userdata discard
    # The metadata key goes before the new filesystem exists. The other order leaves
    # a plaintext f2fs on userdata while the old key is still on /metadata, and a
    # phone that boots in that window has vold map the new superblock with the old
    # key: /data then never mounts and first-stage init cannot repair it.
    make_fresh "$BYNAME/metadata" metadata ext4
    metadata_key
    case $? in
        1) log "/metadata recreated: the old metadata encryption key is gone" ;;
        0) fail "the new /metadata still holds a metadata encryption key" ;;
        *) fail "the new /metadata does not mount" ;;
    esac
    make_data_fs
    # userdata has a filesystem and /metadata is fresh: the pair is coherent and the
    # phone boots. Recording that before the last steps is what keeps a power cut
    # here from replaying the discard on a partition that is already wiped.
    phase=3
    sync
    write_marker coherent 0 2>/dev/null ||
        log "cannot record the coherent state; an interrupted finish replays the wipe"
    finish_reset
}

case "$1" in
    --now|now)
        # Nothing is destroyed before the attempt is recorded, so /persist is a
        # precondition and not a nicety: a wipe that cannot be recorded cannot be
        # finished on the next boot either.
        persist_ready ||
            persist_fail "persist is not usable; a reset that cannot be recorded cannot be finished"
        reset
        ;;
    mark)
        # A request is only worth writing where it can be read back, so this one
        # keeps the hard requirement.
        persist_ready || persist_fail "cannot record the reset on /persist"
        # A fresh request from the user clears any attempt count: the retry limit
        # exists for the automatic retry, not for the person pressing the button.
        # It clears a give-up too, or the next boot would still refuse to map.
        write_marker request 0 || persist_fail "cannot record the reset on /persist"
        rm -f "$GAVEUP" "$BLOCKED" 2>/dev/null
        sync
        log "factory reset recorded for the next boot"
        exit 0
        ;;
    take)
        # /persist first, then the request: without the partition there is no way to
        # know whether a reset was asked for, and running one on a guess would
        # destroy userdata for nothing.
        persist_ready ||
            persist_fail "persist is not usable; cannot tell whether a reset was asked for"
        if [ ! -f "$MARKER" ]; then
            # A give-up is the one state where userdata may have no filesystem or a
            # stale metadata key behind it, so the crypto chain must not be started
            # on it: mapping it produces a phone that shows "Encryption
            # unsuccessful" and cannot be repaired from inside the ROM.
            if [ -f "$GAVEUP" ]; then
                log "a previous reset gave up; userdata is unfinished"
                echo "aera-factory: userdata was left unfinished; Format Data is required" >&2
                exit 1
            fi
            if [ -f "$BLOCKED" ]; then
                # Nothing was destroyed: userdata is intact and only the request is
                # spent, so this says so and lets the boot carry on.
                log "a recorded reset was abandoned after failing twice; Format Data has to be pressed again"
            fi
            exit 3
        fi
        # What was asked for is logged with it, so a wipe that runs at boot can be
        # traced to the request that caused it.
        log "recorded request: $(head -n 1 "$MARKER" 2>/dev/null)"
        # A marker that cannot be read is not a marker that holds no request. The
        # file is kept, because deleting it would throw away the only record of a
        # wipe that may have already started.
        if [ ! -r "$MARKER" ]; then
            log "the request on $MNT cannot be read; leaving it alone"
            exit 4
        fi
        # Existence alone is not a request: a partial write, or a stray file with
        # the right name, must never wipe userdata.
        case "$(marker_kind)" in
            coherent)
                # userdata and /metadata are already coherent: only /cache and /misc
                # are left, so nothing may be discarded a second time.
                finish_reset
                exit $?
                ;;
            request|attempt|retry) : ;;
            *)
                rm -f "$MARKER" 2>/dev/null
                log "the marker holds no request; discarded"
                exit 3
                ;;
        esac
        # Another build's marker is a leftover request that must not wipe userdata
        # weeks later. The guard covers a *request* only: an attempt or a retry is
        # the record of destruction that already happened, and discarding it would
        # leave userdata with nothing on it and nothing left to say why. Both ids
        # have to be real, or a build without the property would throw away every
        # request a build with it ever wrote.
        _take_build=$(marker_build)
        if [ "$(marker_kind)" = request ] && [ -n "$BUILD" ] && [ -n "$_take_build" ] &&
           [ "$_take_build" != "$BUILD" ]; then
            rm -f "$MARKER" 2>/dev/null
            log "the recorded request was written by another recovery build; discarded"
            exit 3
        fi
        if [ "$(marker_kind)" = request ] && [ "$(marker_attempts)" -ge 2 ]; then
            # Out of tries, and nothing was ever destroyed: the request is done, the
            # userdata is not. A give-up here would refuse to decrypt intact data.
            mv -f "$MARKER" "$BLOCKED" 2>/dev/null
            log "the recorded reset already failed twice before touching userdata; not running it again"
            echo "aera-factory: the recorded reset keeps failing; userdata is intact" >&2
            exit 5
        fi
        if [ "$(marker_kind)" = retry ] && [ "$(marker_attempts)" -ge 2 ]; then
            mv -f "$MARKER" "$GAVEUP" 2>/dev/null
            log "the recorded reset already failed twice; not running it again"
            echo "aera-factory: the recorded reset keeps failing; use Format Data" >&2
            exit 1
        fi
        reset
        ;;
    *)
        echo "usage: $0 --now|mark|take" >&2
        exit 2
        ;;
esac

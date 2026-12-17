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
# A wipe only counts when it can be proved. The erase discards userdata, zeros
# its first MiB and reads it back. The new userdata filesystem has to mount,
# and /metadata has to mount with no encryption key in it. The /persist record
# keeps an interrupted reset visible until /cache and /misc are finished.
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

# An unstarted request from another build may be a leftover from a deferred
# reboot that never happened, so it cannot authorize a wipe weeks later.
BUILD="$(getprop ro.build.date.utc_aera)"

# How much of userdata has already been destroyed:
#   1  no wipe has touched userdata.
#   2  userdata may have been destroyed on this run or a prior one.
#   3  userdata and /metadata are coherent, and only the last steps are left.
phase=1
attempts=0

log() {
    echo "aera-factory: $*" > /dev/kmsg 2>/dev/null
    persist_mounted || return 0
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

# A retry remembers how many runs have failed. An attempt records the
# count before that run, so finding it still there consumes one more try.
read_marker() {
    kind=
    if [ -e "$MARKER" ] || [ -L "$MARKER" ]; then
        [ -f "$MARKER" ] ||
            persist_fail "cannot read the request on /persist"
        # Read the file itself, never through a heredoc: this runs from
        # prepdecrypt before /tmp exists, and a heredoc needs a temporary file
        # there. When it could not be made the fields came back empty, and an
        # empty marker is "nothing was requested" - so a recorded wipe was
        # silently skipped on every boot that followed it.
        if [ -s "$MARKER" ]; then
            read -r kind _count _stamp marker_build _rest < "$MARKER" 2>/dev/null ||
                persist_fail "the request on /persist could not be read"
        fi
        case $kind in
            request|attempt|retry)
                case $_count in
                    0|00) attempts=0 ;;
                    1|01) attempts=1 ;;
                    ''|*[!0-9]*) persist_fail "invalid attempt count on /persist" ;;
                    *) attempts=2 ;;
                esac
                ;;
            coherent|'') ;;
            *) persist_fail "unrecognized request on /persist" ;;
        esac
    fi
    case $kind in
        attempt) attempts=$((attempts + 1)); phase=2 ;;
        retry) phase=2 ;;
        coherent) phase=3 ;;
        *)
            # A new request must also remember a wipe that already gave up.
            [ ! -e "$GAVEUP" ] || phase=2
            ;;
    esac
}

write_marker() {
    persist_mounted || return 1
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
    if [ -f "$MARKER" ] && persist_mounted; then
        # Count a refusal before the discard too, so it cannot hide a prior
        # destructive attempt or leave a deferred request retrying every boot.
        _tries=$((attempts + 1))
        if [ "$phase" = 3 ]; then
            write_marker coherent 0 && sync
            log "userdata is coherent; only the last steps of the reset failed"
        elif [ "$_tries" -ge 2 ]; then
            if [ "$phase" = 1 ]; then
                # Nothing was destroyed, so this must not stop the crypto chain:
                # only the request is beyond repair, and the data is intact.
                mv -f "$MARKER" "$BLOCKED" 2>/dev/null
                log "the reset failed twice before touching userdata; userdata is intact"
                echo "aera-factory: the recorded reset keeps failing before it touches userdata" >&2
            else
                mv -f "$MARKER" "$GAVEUP" 2>/dev/null
                log "the reset failed twice; a manual Format Data is required now"
                echo "aera-factory: the reset failed twice; use Format Data" >&2
            fi
            sync
        else
            # The kind follows the phase, because the next boot decides from it:
            # "request" means nothing was destroyed, and "retry" that an
            # earlier run may already have destroyed userdata.
            _kept=0
            case $phase in
                1) write_marker request "$_tries" && _kept=1 ;;
                2) write_marker retry "$_tries" && _kept=1 ;;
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
persist_mounted() {
    _persist_id=$(block_id "$BYNAME/persist") || return 1
    # Match the partition itself, since a directory or another mount can be
    # writable without keeping a request across reboot.
    awk -v mp="$MNT" -v dev="$_persist_id" '
        $5 == mp { mounts++; if ($3 == dev && $4 == "/") correct++ }
        END {if (mounts != 1 || correct != 1) exit 1}' /proc/self/mountinfo
}

persist_ready() {
    if ! persist_mounted; then
        mkdir -p "$MNT" || return 1
        mount -t ext4 -o rw "$BYNAME/persist" "$MNT" 2>/dev/null ||
            mount -t ext4 -o ro "$BYNAME/persist" "$MNT" 2>/dev/null || return 1
    fi
    persist_mounted || return 1
    mount -o remount,rw "$MNT" 2>/dev/null
    persist_mounted || return 1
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
    # Leave a mount that refused the write available for a fresh mount next time.
    umount "$MNT" 2>/dev/null
    return 1
}

block_id() {
    [ -b "$1" ] || return 1
    _node=$(readlink -f "$1") || return 1
    _id=$(cat "/sys/class/block/${_node##*/}/dev") || return 1
    case $_id in
        *[!0-9:]*|:*|*:|*:*:*) return 1 ;;
        *:*) printf '%s\n' "$_id" ;;
        *) return 1 ;;
    esac
}

# A daemon can retain a mount in its own namespace after recovery unmounts it.
# The device number in mountinfo also catches aliases and bind mounts. Awk's
# normal file loop aborts on a vanished PID; getline lets us account for every
# table, and a live process with an unreadable table prevents the wipe.
device_holders() {
    _hdev=$(block_id "$1") || return 1
    # A mapper can hold the device even without a mount or the name "userdata".
    # A failed sysfs read cannot establish that the holder list is empty.
    _maps=$(ls -A "/sys/dev/block/$_hdev/holders") || return 1
    if [ -n "$_maps" ]; then
        printf '%s\n' "$_maps"
        return 0
    fi
    _tables=$(awk -v dev="$_hdev" -v mp="$2" '
        BEGIN {
            for (i = 1; i < ARGC; i++) {
                pid = ARGV[i]
                table = pid "/mountinfo"
                seen = 0
                while ((rc = (getline line < table)) > 0) {
                    seen = 1
                    split(line, fields, " ")
                    if (fields[3] == dev || fields[5] == mp) {
                        print pid
                        exit
                    }
                }
                close(table)
                if (rc < 0 || !seen)
                    print "?" pid
            }
        }' /proc/self /proc/[0-9]*) || return 1
    for _table in $_tables; do
        case $_table in
            '?/proc/self')
                log "cannot read recovery's mount table"
                return 1
                ;;
            '?'*)
                _proc=${_table#?}
                # A zombie has already dropped its mount namespace.
                grep -q '^State:[[:space:]]*Z' "$_proc/status" 2>/dev/null ||
                    [ ! -d "$_proc" ] || {
                        log "cannot read $_proc/mountinfo"
                        return 1
                    }
                ;;
            *) printf '%s\n' "${_table##*/}" ;;
        esac
    done
    return 0
}

check_released() {
    _holders=$(device_holders "$1" "$2") ||
        fail "cannot verify that $2 is released"
    [ -z "$_holders" ] ||
        fail "$2 is still held (first entries: $(printf '%s\n' "$_holders" | head -3 | tr '\n' ' '))"
}

# A lazy unmount hides the filesystem from mountinfo while open references keep
# it pinned. Leave it visible so we can stop the services that keep it busy.
release_data() {
    _dm=$(command -v dmsetup 2>/dev/null)
    [ -n "$_dm" ] || _dm=/sbin/dmsetup
    [ -f "$_dm" ] && [ ! -x "$_dm" ] && chmod 0755 "$_dm" 2>/dev/null

    _i=0
    while :; do
        _targets=$(awk '
            $2 == "/data" || $2 ~ /^\/data\// || $2 ~ /^\/mnt\/user/ ||
            $2 ~ /^\/storage\/emulated/ || $2 ~ /^\/mnt\/runtime/ ||
            $2 == "/sdcard" || $2 == "/mnt/data-check" {print $2}
            END {if (!NR) exit 1}' /proc/mounts) ||
            fail "cannot read recovery's mount table while releasing userdata"
        _targets=$(printf '%s\n' "$_targets" | sort -r) ||
            fail "cannot order the userdata mount points"
        for _t in $_targets; do
            umount "$_t" 2>/dev/null
        done
        umount "$BYNAME/userdata" 2>/dev/null
        # The sysfs holder list is the proof. dmsetup can fail for reasons other
        # than a missing mapping, so its status cannot establish release.
        [ ! -x "$_dm" ] || "$_dm" remove userdata 2>/dev/null
        _left=$(device_holders "$BYNAME/userdata" /data) ||
            fail "cannot verify that userdata is released"
        [ -n "$_left" ] || return 0
        [ "$_i" -lt 30 ] ||
            fail "userdata is still held (first entries: $(printf '%s\n' "$_left" | head -3 | tr '\n' ' '))"
        if [ "$_i" -eq 0 ]; then
            for _svc in wpa_supplicant cnss-daemon macloader qrtr-ns; do
                setprop ctl.stop "$_svc" 2>/dev/null
            done
        fi
        sleep 0.2
        _i=$((_i + 1))
    done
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

erase_userdata() {
    _edev=$BYNAME/userdata
    _etype=$(probe_type "$_edev")
    write_marker attempt "$attempts" ||
        fail "cannot record the attempt on /persist"
    sync || fail "cannot sync the attempt to /persist"
    # A storage event can recreate a mount after release_data. The table check
    # shows where it is held, but only the exclusive opens in blkdiscard and
    # make_f2fs can protect the actual writes, including against hidden mounts.
    check_released "$_edev" /data
    phase=2
    if ! _secure=$(blkdiscard -s "$_edev" 2>&1) &&
       ! _discard=$(blkdiscard "$_edev" 2>&1); then
        fail "cannot discard userdata (secure: $_secure; regular: $_discard)"
    fi
    if ! _zero=$(blkdiscard -z -l 1048576 "$_edev" 2>&1); then
        fail "cannot zero the start of userdata: $_zero"
    fi
    sync
    # This proves the whole zeroed range reads back, not that the flash cells
    # are clear. A comparison also fails on a short read or an I/O error.
    cmp -s -n 1048576 "$_edev" /dev/zero ||
        fail "the first MiB of userdata could not be read back as zeros"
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
    if ! _metadata_mount=$(mount -t ext4 -o ro "$BYNAME/metadata" /mnt/metadata-check 2>&1); then
        log "cannot mount the new /metadata: $_metadata_mount"
        return 2
    fi
    if [ -e /mnt/metadata-check/vold/metadata_encryption/key/encrypted_key ]; then
        _mkstate=0
    else
        _mkstate=1
    fi
    umount /mnt/metadata-check 2>/dev/null
    return $_mkstate
}

release_partition() {
    # The check mount can survive an interrupted verification.
    [ "$2" != metadata ] || umount /mnt/metadata-check 2>/dev/null
    # init mounts /metadata from the fstab while recovery starts, so a reset that
    # runs at that moment can lose the race to it and find it still mounted. Ask
    # again for a few seconds instead of failing the whole reset over that.
    _rp_tries=0
    _rp_released=0
    while [ "$_rp_tries" -lt 20 ]; do
        umount "/$2" 2>/dev/null
        umount "$1" 2>/dev/null
        if _rp_holders=$(device_holders "$1" "/$2"); then
            [ -n "$_rp_holders" ] || { _rp_released=1; break; }
        fi
        _rp_tries=$((_rp_tries + 1))
        sleep 0.5
    done
    [ "$_rp_released" = 1 ] || check_released "$1" "/$2"
}

make_fresh() {
    # $1 device, $2 label, $3 filesystem
    _fdev=$1
    [ -b "$_fdev" ] || fail "no $3 partition at $_fdev"
    release_partition "$_fdev" "$2"
    case $3 in
        ext4)
            # Its output is kept: the reason a format is refused is the only thing
            # that says what to release, and throwing it away leaves the record with
            # a failure and nothing behind it.
            if ! _mkfs=$(mke2fs -t ext4 -F -b 4096 -I 512 -L "$2" "$_fdev" 2>&1); then
                fail "cannot make $2 afresh: $_mkfs"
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
        fail "cannot make the f2fs filesystem on userdata: $_mf2fs"
    fi
    sync
    [ "$(probe_type "$_ddev")" = f2fs ] ||
        fail "userdata does not probe as f2fs after the format"
    # A superblock that probes is not a filesystem that mounts. Mount it once,
    # read-only, so the reset never reports a wipe that leaves the phone without a
    # usable partition.
    umount /mnt/data-check 2>/dev/null
    mkdir -p /mnt/data-check
    if ! _data_mount=$(mount -t f2fs -o ro "$_ddev" /mnt/data-check 2>&1); then
        fail "the new f2fs filesystem does not mount: $_data_mount"
    fi
    umount /mnt/data-check 2>/dev/null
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
    for _pc in blkdiscard awk cmp; do
        command -v "$_pc" >/dev/null 2>&1 || fail "$_pc is missing from this ramdisk"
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
    persist_mounted || fail "cannot clear the request from an unmounted /persist"
    rm -f "$GAVEUP" 2>/dev/null || fail "cannot clear the give-up marker"
    rm -f "$MARKER" 2>/dev/null
    if [ -f "$MARKER" ]; then
        # A request left behind means the next boot wipes the userdata this run just
        # created, with nobody asking. An emptied marker is discarded by take(), so
        # truncating is a safe last resort where deleting failed.
        : > "$MARKER" 2>/dev/null ||
            fail "the request could not be cleared from /persist"
        log "the request file could not be removed; emptied it instead"
    fi
    sync || fail "cannot sync the cleared request to /persist"
    log "factory reset complete"
    return 0
}

reset() {
    log "factory reset starting"
    preflight
    release_data
    # A known-busy /metadata must stop the wipe before userdata is erased.
    release_partition "$BYNAME/metadata" metadata
    erase_userdata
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
    if ! write_marker coherent 0 || ! sync; then
        fail "cannot record the coherent state on /persist"
    fi
    finish_reset
}

case "$1" in
    --now|now)
        # Nothing is destroyed before the attempt is recorded, so /persist is a
        # precondition and not a nicety: a wipe that cannot be recorded cannot be
        # finished on the next boot either.
        persist_ready ||
            persist_fail "persist is not usable; a reset that cannot be recorded cannot be finished"
        read_marker
        # The automatic limit must not prevent a manual recovery from a give-up.
        attempts=0
        if [ "$phase" = 3 ]; then
            finish_reset
        else
            reset
        fi
        ;;
    mark)
        persist_ready || persist_fail "cannot record the reset on /persist"
        read_marker
        # Pressing Format Data again grants fresh tries, but a failed next boot
        # must still remember whether userdata was already destroyed.
        if [ "$phase" = 2 ]; then
            write_marker retry 0 || persist_fail "cannot record the reset on /persist"
        else
            write_marker request 0 || persist_fail "cannot record the reset on /persist"
        fi
        sync || persist_fail "cannot sync the request to /persist"
        rm -f "$GAVEUP" "$BLOCKED" 2>/dev/null
        log "factory reset recorded for the next boot"
        exit 0
        ;;
    take)
        persist_ready ||
            persist_fail "persist is not usable; cannot tell whether a reset was asked for"
        read_marker
        case $kind in
            '')
                if [ "$phase" = 2 ]; then
                    log "a previous reset gave up; userdata is unfinished"
                    echo "aera-factory: userdata was left unfinished; Format Data is required" >&2
                    exit 1
                fi
                if [ -f "$BLOCKED" ]; then
                    log "a recorded reset was abandoned after failing twice; Format Data has to be pressed again"
                fi
                exit 3
                ;;
            coherent)
                # Repeating the discard here would erase a usable filesystem.
                finish_reset
                exit $?
                ;;
        esac
        log "recorded request: $kind $attempts $_stamp $marker_build"
        # A request from a previous build can be stale. An attempt or retry
        # records possible destruction and has to survive a recovery reflash.
        if [ "$kind" = request ] && [ "$phase" = 1 ] && [ -n "$BUILD" ] &&
           [ -n "$marker_build" ] && [ "$marker_build" != "$BUILD" ]; then
            rm -f "$MARKER" 2>/dev/null
            log "the recorded request was written by another recovery build; discarded"
            exit 3
        fi
        if [ "$attempts" -ge 2 ]; then
            fail "the recorded reset is out of tries"
        fi
        reset
        ;;
    *)
        echo "usage: $0 --now|mark|take" >&2
        exit 2
        ;;
esac

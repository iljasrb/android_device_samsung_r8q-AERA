#!/system/bin/sh
# Repair the Wi-Fi runtime state an older build left in the real /data.
#
# This used to live in wlan-start.sh, so it only ran when the user enabled
# recovery Wi-Fi: whoever flashed the fixed image and rebooted straight to
# Android kept the damage. It is its own script now, so it can run at boot
# regardless of the WLAN bring-up, and it is safe to run at any time.
#
# What an older build left behind, and what is done about it:
#
#   - the socket directories carry recovery's SELinux label, so Android's
#     cnss-daemon is denied unlinking the stale cnss_user_server ("Address
#     already in use") and Wi-Fi, hotspot and networking stay dead until /data is
#     wiped. Android recreates both directories on its next boot, so they are
#     removed.
#   - hostapd's directory was caught by the old recursive chown and left owned by
#     system, so hostapd cannot write its config and starting the hotspot fails.
#     It holds Android's saved hotspot name and password, so it is repaired, not
#     removed.
#   - macloader's notes in /data/vendor/conn took the same recursive chown. They
#     are put back to the ownership and modes the phone's own init gives them, so
#     macloader can write .psm.info and the MAC address again.
#
# Nothing is repaired unless it is actually wrong: the numeric owner and the mode
# are compared before any chown or chmod runs, so a ROM that is healthy is left
# exactly as it is. Symlinks are skipped, never followed: a chown through a link
# would repair its target instead of the entry.
#
# Trigger: /system/bin/sh /system/bin/heal-wlan-state.sh
LOG=/tmp/heal-wlan.log
# Append instead of truncating: a boot-time run's record must survive the later
# run that wlan-start.sh makes before it puts its tmpfs over these directories.
log() {
    echo "$(cut -d' ' -f1 /proc/uptime) heal-wlan: $*" >> "$LOG"
    echo "heal-wlan: $*" > /dev/kmsg 2>/dev/null
}

# The caller runs this through a helper that reports only whether the shell ran,
# never the exit code, so the answer is also written where it can be read: ok,
# pending (nothing to repair is visible yet) or failed. Both are kept, because
# the exit code is still what a shell caller sees.
STATUS=${HEAL_STATUS:-/tmp/heal-wlan.status}
# Cleared first: a run that is killed before it reaches answer() must not leave the
# previous run's verdict standing for a repair that never happened.
: > "$STATUS" 2>/dev/null
answer() {
    printf '%s\n' "$2" > "$STATUS" 2>/dev/null
    exit "$1"
}

repaired=0
deleted=0
skipped=0
failed=0

# Nothing to do while userdata is not mounted: a locked or wiped /data has no
# state to repair, and anything created in it here would carry recovery's label.
if [ ! -d /data/vendor ]; then
    # 3 = "not visible yet": the caller must keep the attempt open. Answering 0
    # here would look like a finished repair on a userdata that has no such tree.
    log "/data/vendor is not reachable; leaving the repair for the next mount"
    answer 3 pending
fi

# The owners the phone's own init gives these entries, resolved once to numbers so
# the comparison per entry does not parse names. Android's AIDs are fixed, so the
# numbers stand in when the ramdisk has no passwd to resolve the names from.
WIFI_UID="$(id -u wifi 2>/dev/null)"
WIFI_GID="$(id -g wifi 2>/dev/null)"
SYS_UID="$(id -u system 2>/dev/null)"
ROOT_GID="$(id -g root 2>/dev/null)"
[ -n "$WIFI_UID" ] || WIFI_UID=1010
[ -n "$WIFI_GID" ] || WIFI_GID=1010
[ -n "$SYS_UID" ] || SYS_UID=1000
[ -n "$ROOT_GID" ] || ROOT_GID=0

# Repair one entry, and only when it is actually wrong: the current uid, gid and
# mode are read first, so an entry that already carries the right ones is counted
# as skipped and left untouched.
fix_entry() {
    # $1 = path, $2 = uid, $3 = gid, $4 = octal mode, '' to leave the mode alone
    [ -e "$1" ] || [ -L "$1" ] || return 0
    if [ -L "$1" ]; then
        skipped=$((skipped + 1))
        return 0
    fi
    heal_uid="$(stat -c %u "$1" 2>/dev/null)"
    heal_gid="$(stat -c %g "$1" 2>/dev/null)"
    heal_mode="$(stat -c %a "$1" 2>/dev/null)"
    heal_changed=0
    # An unreadable ownership is not a wrong one: comparing it as a mismatch would
    # chown blind and count the result as a repair.
    if [ -z "$heal_uid" ] || [ -z "$heal_gid" ]; then
        log "cannot read the ownership of $1"
        failed=$((failed + 1))
        return 0
    fi
    if [ "$heal_uid" != "$2" ] || [ "$heal_gid" != "$3" ]; then
        if chown "$2:$3" "$1" 2>>"$LOG"; then
            heal_changed=1
        else
            log "cannot chown $1 to $2:$3"
            failed=$((failed + 1))
            return 0
        fi
    fi
    # stat prints the mode without its leading zero (0770 is "770").
    if [ -n "$4" ] && [ "$heal_mode" != "${4#0}" ]; then
        if chmod "$4" "$1" 2>>"$LOG"; then
            heal_changed=1
        else
            log "cannot chmod $1 to $4"
            failed=$((failed + 1))
            return 0
        fi
    fi
    if [ "$heal_changed" = 1 ]; then
        repaired=$((repaired + 1))
    else
        skipped=$((skipped + 1))
    fi
}

# /data/vendor/wifi is a separate mount only when the WLAN bring-up stacked one of
# its tmpfs overlays there. That is not the real /data: the sockets in it belong
# to the daemons that are running right now, and there is nothing to repair.
wifi_real=1
# Both ids have to exist before a difference means anything: a directory that is
# not there yet (a freshly wiped userdata, or a ROM that has not written
# /data/vendor/wifi) makes stat print nothing, and comparing that against the
# parent's id would report an overlay that is not there and skip the repair.
wifi_dev="$(stat -c %d /data/vendor/wifi 2>/dev/null)"
vendor_dev="$(stat -c %d /data/vendor 2>/dev/null)"
if [ -n "$wifi_dev" ] && [ -n "$vendor_dev" ] && [ "$wifi_dev" != "$vendor_dev" ]; then
    wifi_real=0
    log "a tmpfs is over /data/vendor/wifi; that is the WLAN overlay, not userdata"
fi

if [ "$wifi_real" = 1 ] && [ -d /data/vendor/wifi ] && [ ! -L /data/vendor/wifi ]; then
    # The only entries that are deleted: socket directories that Android recreates
    # on its next boot. Everything else below is repaired in place, and that
    # includes the parent of wpa/sockets: this platform's supplicant keeps its
    # configuration in /data/vendor/wifi/wpa, so only the sockets below it go.
    for stale in /data/vendor/wifi/sockets /data/vendor/wifi/wpa/sockets; do
        # A symlinked wpa would make the removal land wherever the link points, so
        # only a real directory (or a socket path inside one) is touched.
        case "$stale" in
            */wpa/sockets)
                if [ -L /data/vendor/wifi/wpa ]; then
                    log "refusing to touch a symlinked /data/vendor/wifi/wpa"
                    skipped=$((skipped + 1))
                    continue
                fi
                ;;
        esac
        if [ -e "$stale" ] || [ -L "$stale" ]; then
            if rm -rf "$stale" 2>>"$LOG"; then
                log "removed the stale $stale"
                deleted=$((deleted + 1))
            else
                log "cannot remove $stale"
                failed=$((failed + 1))
            fi
        fi
    done

    if [ -d /data/vendor/wifi/hostapd ] && [ ! -L /data/vendor/wifi/hostapd ]; then
        # find without -L does not follow links and only -type f / -type d are
        # repaired, so a link inside the tree is never chowned through. The list
        # is walked from a file rather than a pipe, so the counters below survive
        # (a pipeline would run in its own subshell).
        HEAL_LIST=/tmp/heal-wlan.list.$$
        : > "$HEAL_LIST" 2>>"$LOG"
        find /data/vendor/wifi/hostapd 2>>"$LOG" >> "$HEAL_LIST" ||
            {
                log "cannot list /data/vendor/wifi/hostapd"
                failed=$((failed + 1))
            }
        while IFS= read -r entry; do
            if [ -d "$entry" ]; then
                # Android's init gives every hostapd directory 0770 wifi:wifi.
                fix_entry "$entry" "$WIFI_UID" "$WIFI_GID" 0770
            elif [ -f "$entry" ]; then
                # The modes of the files are the phone's choice; the owner is what
                # the old recursive chown broke.
                fix_entry "$entry" "$WIFI_UID" "$WIFI_GID" ''
            else
                skipped=$((skipped + 1))
            fi
        done < "$HEAL_LIST"
        rm -f "$HEAL_LIST" 2>/dev/null
    fi
fi

# macloader's notes: the ownership and modes the phone's own init gives them. They
# sit outside the wifi directory and have their own overlay, so the same check
# applies before anything is repaired.
if [ -d /data/vendor/conn ] && [ ! -L /data/vendor/conn ] &&
   [ "$(stat -c %d /data/vendor/conn 2>/dev/null)" = "$(stat -c %d /data/vendor 2>/dev/null)" ]; then
    fix_entry /data/vendor/conn "$WIFI_UID" "$WIFI_GID" 0771
    fix_entry /data/vendor/conn/.wificable.info "$SYS_UID" "$ROOT_GID" 0666
    fix_entry /data/vendor/conn/.psm.info "$WIFI_UID" "$WIFI_GID" 0644
    fix_entry /data/vendor/conn/.ant.info "$WIFI_UID" "$WIFI_GID" 0644
fi

# A failed repair is reported first: it is a real result, while the deferred case
# below has not looked at anything yet.
if [ "$failed" -gt 0 ]; then
    log "entries repaired=$repaired deleted=$deleted skipped=$skipped failed=$failed"
    # The summary carries the detail; the status only says whether every repair
    # went through, so the caller's log line means something.
    answer 1 failed
fi

# Nothing was visible: the caller must keep the attempt open. A mounted but still
# encrypted userdata, or a ROM that has not written /data/vendor/wifi yet, lands
# here, and consuming the one attempt would leave the damage in place.
if [ "$wifi_real" = 1 ] &&
   { [ ! -d /data/vendor/wifi ] || [ -L /data/vendor/wifi ]; }; then
    log "no reachable /data/vendor/wifi yet; leaving the repair for the next mount"
    answer 3 pending
fi
log "entries repaired=$repaired deleted=$deleted skipped=$skipped"
answer 0 ok

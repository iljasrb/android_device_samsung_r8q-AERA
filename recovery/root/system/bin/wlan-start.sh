#!/system/bin/sh
# Bring up the built-in QCA6390 WLAN stack in recovery.
#
# The kernel is monolithic: the host driver is built in and is asked to load
# by writing ON to /dev/wlan. Recovery ships the chip's firmware, the daemons
# and the configs in its ramdisk so they are available with any installed ROM.
#
# The kernel's firmware_class.path is the modem's image folder
# (/vendor/firmware_mnt/image), which is where the IPA firmware lives. That
# directory is overlaid with a tmpfs of symlinks to the real apnhlos image,
# plus a qca6390 symlink to the bundled WLAN images, so both the IPA and the
# WLAN firmware load.
#
# Reference: Skyward r8q (devices/r8q.toml, crates/skyward/src/wlan.rs) and
# the bronco recovery's docs/wifi-support.md.

LOG=/tmp/wlan-start.log
: > "$LOG"

# TWRP's Fixup_Time resets the clock to the image's 2020 timestamp after init.
# Re-seed it once recovery is up so GnuTLS does not reject current TLS
# certificates as "not yet valid" (the RTC itself is not writable here).
# ro.build.date is a human-readable string that toybox date cannot parse, and
# TWRP zeroes ro.build.date.utc, so use the epoch it preserves in
# ro.build.date.utc_aera.
BUILD_EPOCH="$(getprop ro.build.date.utc_aera)"
[ -n "$BUILD_EPOCH" ] || BUILD_EPOCH="$(getprop ro.build.date.utc)"
case "$BUILD_EPOCH" in
    ''|0|*[!0-9]*) BUILD_EPOCH="" ;;
esac
if [ -n "$BUILD_EPOCH" ]; then
    now="$(date -u +%s)"
    if [ "$now" -lt "$BUILD_EPOCH" ]; then
        date -u -s "@$BUILD_EPOCH" 2>>"$LOG" || true
    fi
else
    echo "wlan-start: no build epoch; clock not re-seeded" >> "$LOG"
fi
log() {
    echo "$(cut -d' ' -f1 /proc/uptime) wlan-start: $*" >> "$LOG"
    echo "wlan-start: $*" > /dev/kmsg 2>/dev/null
    if [ -f /tmp/recovery.log ]; then
        printf 'I:wlan-start: %s\n' "$*" >> /tmp/recovery.log
    fi
}
# Whole seconds since boot, from the same file log() timestamps with. The cnss
# gate uses it for a single monotonic deadline instead of a counter per step.
# The ids the phone's own init uses. Names are resolved when they are there, and the
# Android AIDs stand in when the ramdisk has no passwd to resolve them from: a chown
# that cannot look a name up fails, and the WLAN state is built inside that chain.
wifi_uid="$(id -u wifi 2>/dev/null)"; [ -n "$wifi_uid" ] || wifi_uid=1010
wifi_gid="$(id -g wifi 2>/dev/null)"; [ -n "$wifi_gid" ] || wifi_gid=1010
system_uid="$(id -u system 2>/dev/null)"; [ -n "$system_uid" ] || system_uid=1000
system_gid="$(id -g system 2>/dev/null)"; [ -n "$system_gid" ] || system_gid=1000

uptime_s() {
    up="$(cut -d' ' -f1 /proc/uptime)"
    echo "${up%%.*}"
}

# Retire markers written by old builds and repair legacy Android state only on
# mounted userdata. The Qualcomm tools use a separate mount namespace now.
heal_real_data() {
    grep -q ' /data ' /proc/mounts || return 0
    [ -d /data/vendor ] && [ ! -L /data/vendor ] || return 0
    parent_dev="$(stat -c %d /data/vendor 2>/dev/null)" || return 0
    for marker in /data/vendor/wifi/.aera-wifi-tmpfs /data/vendor/conn/.aera-conn-tmpfs; do
        directory="${marker%/*}"
        [ ! -L "$directory" ] || continue
        [ "$(stat -c %d "$directory" 2>/dev/null)" = "$parent_dev" ] || continue
        rm -f "$marker" 2>>"$LOG"
    done
    /system/bin/sh /system/bin/heal-wlan-state.sh 2>>"$LOG"
    log "heal-wlan-state.sh exited $?"
}

# The audio side needs no radio: the ADSP and its protection-domain services are
# started even when the WLAN bring-up was skipped.
start_audio_stack() {
    # Everything below writes under /vendor: it creates /vendor/dsp and mounts
    # the dsp partition there, and init runs pd-mapper and pm-service out of
    # /vendor/bin. That is only ever the recovery's own ramdisk. If an installer
    # left Android's real vendor partition mounted at /vendor, the mount and the
    # binaries would write into the phone's vendor partition, so refuse instead.
    # An unreadable type is not evidence of a foreign vendor: the mount check below
    # is the honest test for that, and guessing here would cost the audio stack.
    case "$(stat -f -c %T /vendor 2>/dev/null)" in
        ''|rootfs|tmpfs) ;;
        *)
            log "audio skipped: the ROM's vendor is in the way at /vendor"
            return 0
            ;;
    esac
    if grep -q ' /vendor ' /proc/mounts; then
        log "audio skipped: a vendor mount is in the way at /vendor"
        return 0
    fi
    # The ADSP loads its AVS shared libraries (the audio_pd modules: decoders,
    #     fluence, ASM/ADM/AFE) from the dsp partition, which the phone's fstab
    #     mounts at /vendor/dsp. Recovery never mounts it, so the ADSP comes up
    #     without the ASM service and every PCM stream open fails with
    #     ADSP_EFAILED. Mount it before boot-adsp so the modules are present when
    #     the ADSP is brought out of reset.
    mkdir -p /vendor/dsp
    grep -q ' /vendor/dsp ' /proc/mounts ||
        mount -o ro,nosuid,nodev,barrier=1 /dev/block/bootdevice/by-name/dsp \
            /vendor/dsp 2>>"$LOG"
    # The mount decides whether the ADSP can find its AVS libraries at all. The
    # old line counted the modules in an empty directory and printed "0 adsp
    # modules" as if that were a result, so say what really happened.
    if ! grep -q ' /vendor/dsp ' /proc/mounts; then
        log "audio: the dsp partition did not mount; the ADSP has no AVS libraries"
    else
        log "audio: dsp mounted with $(ls /vendor/dsp/adsp 2>/dev/null | wc -l) adsp modules"
    fi

    # The audio PDR (avs/audio) is mapped by the Qualcomm protection-domain
    #     services. The phone's own init starts them from init.recovery.modem.rc,
    #     which recovery does not import. Start them after the WLAN bring-up so
    #     their QMI/QRTR use cannot race the cnss-daemon, then boot the ADSP once
    #     the PDR services are up.
    [ -e /sys/kernel/boot_adsp/boot ] ||
        log "audio: no adsp boot node; the ADSP cannot be brought out of reset"
    setprop ctl.start pd-mapper
    setprop ctl.start pm-service
    setprop ctl.start boot-adsp
    # ctl.start is asynchronous, so read the states after init has had a moment:
    # sampled too early, a healthy bring-up is logged as a failure. Two seconds is
    # a bound on the wait, not a delay.
    _i=0
    while [ "$_i" -lt 20 ] &&
          { [ "$(getprop init.svc.pd-mapper)" != running ] ||
            [ "$(getprop init.svc.pm-service)" != running ]; }; do
        sleep 0.1
        _i=$((_i + 1))
    done
    # What init reports, not what was asked for: a service that fails to start is
    # the difference between a silent ADSP and a working one.
    log "audio: pd-mapper=$(getprop init.svc.pd-mapper) pm-service=$(getprop init.svc.pm-service) boot-adsp=$(getprop init.svc.boot-adsp)"
}

WLAN=/system/etc/aera-wlan
WLAN_STATE=/tmp/aera-wlan-data
WIFI_STATE="$WLAN_STATE/vendor/wifi"
CONN_STATE="$WLAN_STATE/vendor/conn"
CNSS_SOCKET="$WIFI_STATE/sockets/cnss_user_server"
APNHLOS=/tmp/apnhlos
FW=/vendor/firmware_mnt

# The ROM's vendor must not be mounted at /vendor while this script runs. Every
# config below is written into the recovery's own /vendor, and the Qualcomm
# config and MAC files are also written there by the backend: on the real
# partition they would change Android's Wi-Fi identity. An installer can leave
# that mount behind, so release it before anything else runs.
if grep -q ' /vendor ' /proc/mounts; then
    log "releasing a /vendor mount left by an installer"
    umount /vendor 2>>"$LOG" || umount -l /vendor 2>>"$LOG"
    if grep -q ' /vendor ' /proc/mounts; then
        log "the /vendor mount is still there; skipping the WLAN bring-up"
        start_audio_stack
        exit 0
    fi
fi

# A Wi-Fi toggle can reuse an initialized radio. After an installer has
# released firmware mounts or stopped CNSS, rebuild those resources first.
if [ -e /sys/class/net/wlan0 ] && [ -L "$FW/image/qca6390" ] &&
   [ -S "$CNSS_SOCKET" ] && [ "$(getprop init.svc.cnss-daemon)" = running ]; then
    log "wlan0 already present"
    ifconfig wlan0 up 2>>"$LOG"
    setprop ctl.start wpa_supplicant
    start_audio_stack
    exit 0
fi

heal_real_data
# All entries are in recovery's /tmp. Each service binds this directory over
# /data inside its own namespace before opening any vendor state.
if ! (
    mkdir -p "$WIFI_STATE/sockets" "$WIFI_STATE/wpa/sockets" "$CONN_STATE" &&
    chown "$system_uid:$system_gid" "$WIFI_STATE/sockets" "$WIFI_STATE/wpa/sockets" &&
    chown "$wifi_uid:$wifi_gid" "$CONN_STATE" &&
    chmod 0755 "$WLAN_STATE" "$WLAN_STATE/vendor" "$WIFI_STATE" "$WIFI_STATE/wpa" &&
    chmod 0770 "$WIFI_STATE/sockets" &&
    chmod 0777 "$WIFI_STATE/wpa/sockets" &&
    chmod 0771 "$CONN_STATE"
) 2>>"$LOG"; then
    log "cannot prepare private WLAN userdata"
    start_audio_stack
    exit 1
fi

# A later install must release the firmware mounts recreated below.
setprop aera.mounts.released 0

# Build the kernel's firmware path from the phone's IPA firmware and the
# WLAN images shipped in recovery.
mkdir -p "$APNHLOS"
if ! grep -q " $APNHLOS " /proc/mounts &&
   ! mount -t vfat -o ro /dev/block/bootdevice/by-name/apnhlos "$APNHLOS" 2>>"$LOG"; then
    log "APNHLOS unavailable; IPA firmware may be missing"
fi
if umount "$FW" 2>/dev/null; then
    log "fw unmounted"
else
    log "no firmware mount was there to release"
fi
mkdir -p "$FW"
if ! mount -t tmpfs tmpfs "$FW" 2>>"$LOG"; then
    log "cannot mount the firmware overlay"
    start_audio_stack
    exit 1
fi
log "tmpfs mounted"
mkdir -p "$FW/image"
for f in "$APNHLOS"/image/*; do
    [ -e "$f" ] && ln -sfn "$f" "$FW/image/"
done
ln -sfn "$WLAN/firmware/qca6390" "$FW/image/qca6390"
# The CS35L41 speaker/earpiece amps load their protection DSP firmware and
# calibration from the same image folder.
for f in "$WLAN"/firmware/cs35l40-*; do
    [ -e "$f" ] || continue
    ln -sfn "$f" "$FW/image/${f##*/}"
done
# pd-mapper runs as the system uid and reads the protection-domain JSON from
# this folder. The apnhlos vfat is mounted root-only (fmask=0077), so the
# symlinked .jsn files are unreadable to it and it parses zero configs; the
# audio PDR (avs/audio) is then never published to the service locator and the
# ADSP rejects every stream open. Copy the JSON as plain files and make the
# folder traversable so pd-mapper can read it.
chmod 0755 "$FW/image"
for f in "$APNHLOS"/image/*.jsn; do
    [ -e "$f" ] || continue
    rm -f "$FW/image/${f##*/}"
    cp "$f" "$FW/image/${f##*/}"
    chmod 0644 "$FW/image/${f##*/}"
done
if [ -e "$FW/image/qca6390" ]; then
    log "symlinks done"
else
    log "the qca6390 firmware link does not resolve; the driver has no firmware"
fi
log "pd-mapper json: $(ls "$FW/image"/*.jsn 2>/dev/null | wc -l) files"
log "firmware: apnhlos=$(grep -c " $APNHLOS " /proc/mounts) qca6390=$(readlink "$FW/image/qca6390")"

# Write the host-driver and supplicant configs to recovery's ramdisk.
mkdir -p /vendor/etc/wifi /etc/firmware/wlan /tmp/recovery
cp -f "$WLAN/WCNSS_qcom_cfg.ini" /vendor/etc/wifi/ 2>>"$LOG"
cp -f "$WLAN/WCNSS_qcom_cfg.ini" /etc/firmware/wlan/ 2>>"$LOG"
# The AERA supplicant drops to the wifi uid, so it must be able to walk to
# the config and read it. The vendor config carries options this build does
# not use; a minimal one with sae_pwe=2 (WPA3/SAE, as the stock config has)
# is what the recovery needs.
chmod 0755 /vendor/etc /vendor/etc/wifi
cat > /vendor/etc/wifi/wpa_supplicant.conf <<EOF
ctrl_interface=/tmp/recovery/sockets
update_config=1
sae_pwe=2
pmf=1
EOF
cp -f /vendor/etc/wifi/wpa_supplicant.conf /tmp/recovery/ 2>>"$LOG"
chmod 0644 /vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/etc/wifi/wpa_supplicant.conf

# The host driver asks the firmware loader for wlan/qca_cld/WCNSS_qcom_cfg.ini
# (not wlan/WCNSS_qcom_cfg.ini). Put it where the loader looks.
mkdir -p "$FW/image/wlan/qca_cld" /vendor/firmware/wlan/qca_cld
cp -f /vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/firmware/wlan/qca_cld/ 2>>"$LOG"
ln -sfn /vendor/etc/wifi/WCNSS_qcom_cfg.ini "$FW/image/wlan/qca_cld/WCNSS_qcom_cfg.ini"
[ -e /vendor/firmware/wlan/qca_cld/wlan_mac.bin ] &&
    ln -sfn /vendor/firmware/wlan/qca_cld/wlan_mac.bin "$FW/image/wlan/qca_cld/wlan_mac.bin"
# -C is only used when -c is absent; the control interface belongs in the
# config file.
grep -q '^ctrl_interface=' /tmp/recovery/wpa_supplicant.conf ||
    echo 'ctrl_interface=/tmp/recovery/sockets' >> /tmp/recovery/wpa_supplicant.conf
log "configs written"

# The AERA backend fires the bring-up by setting sys.aera.wlan.up=1 and then
# waits only 20 s for init.svc.wpa_supplicant to reach "running". Everything
# from here on (firmware symlinks, cnss-daemon, /dev/wlan, the interface) is
# slower than that, so start the wrapper now that its config and control
# directory exist: it keeps the service "running" and execs the real
# supplicant once wlan0 appears.
mkdir -p /tmp/recovery/sockets
chmod 0755 /tmp/recovery
chown "$wifi_uid:$wifi_gid" /tmp/recovery/sockets
chmod 0777 /tmp/recovery/sockets
setprop ctl.start wpa_supplicant
log "supplicant wrapper started"

# Program the IPA's SMMU view before loading the WLAN host driver.
if [ ! -e /dev/ipa ]; then
    log "no /dev/ipa node; the IPA cannot be told the SMMU view"
elif echo 1 > /dev/ipa 2>>"$LOG"; then
    log "ipa ready"
else
    log "cannot write /dev/ipa; the host driver may refuse to probe"
fi

# The MAC node belongs to the wifi user that runs macloader.
[ -e /sys/wifi/mac_addr ] && chown "$wifi_uid:$wifi_gid" /sys/wifi/mac_addr &&
    chmod 0660 /sys/wifi/mac_addr

# Give QRTR and CNSS a single deadline. Stop any previous CNSS process before
# removing its socket, then wait for the new process to bind it.
gate_start="$(uptime_s)"
gate_deadline=$((gate_start + 20))
log "cnss gate open for 20s (deadline ${gate_deadline}s uptime)"
setprop ctl.stop cnss-daemon
while [ "$(getprop init.svc.cnss-daemon)" != stopped ] &&
      [ -n "$(getprop init.svc.cnss-daemon)" ] &&
      [ "$(uptime_s)" -lt "$gate_deadline" ]; do
    sleep 0.1
done
if [ "$(getprop init.svc.cnss-daemon)" = running ] || ! rm -f "$CNSS_SOCKET" 2>>"$LOG"; then
    log "cannot release the previous CNSS socket"
    setprop ctl.stop wpa_supplicant
    start_audio_stack
    exit 1
fi

setprop ctl.start qrtr-ns
while [ "$(getprop init.svc.qrtr-ns)" != running ] &&
      [ "$(uptime_s)" -lt "$gate_deadline" ]; do
    sleep 0.1
done

cnss_pid=""
daemon_ready=0
if [ "$(getprop init.svc.qrtr-ns)" = running ]; then
    setprop ctl.start cnss-daemon
    while [ "$(uptime_s)" -lt "$gate_deadline" ]; do
        if [ -S "$CNSS_SOCKET" ] && [ "$(getprop init.svc.cnss-daemon)" = running ]; then
            cnss_pid="$(getprop init.svc_debug_pid.cnss-daemon)"
            if [ -n "$cnss_pid" ]; then
                daemon_ready=1
                break
            fi
        fi
        sleep 0.1
    done
fi
if [ "$daemon_ready" = 1 ]; then
    log "cnss-daemon ready (pid $cnss_pid) after $(( $(uptime_s) - gate_start ))s"
else
    log "CNSS startup timed out before driver calibration"
    setprop ctl.stop wpa_supplicant
    setprop ctl.stop cnss-daemon
    setprop ctl.stop qrtr-ns
    start_audio_stack
    exit 1
fi

if [ -e /sys/class/net/wlan0 ]; then
    log "restored the WLAN services for the existing interface"
    ifconfig wlan0 up 2>>"$LOG"
    start_audio_stack
    exit 0
fi

# Check again immediately before handing the firmware to the kernel.
if [ ! -S "$CNSS_SOCKET" ] || [ "$(getprop init.svc_debug_pid.cnss-daemon)" != "$cnss_pid" ] ||
   [ "$(getprop init.svc.cnss-daemon)" != running ]; then
    log "cnss-daemon went away before fs_ready"
    setprop ctl.stop wpa_supplicant
    setprop ctl.stop cnss-daemon
    setprop ctl.stop qrtr-ns
    start_audio_stack
    exit 1
fi

skip_wlan0_wait=0
# Tell the kernel the filesystem is ready so it can start cold-boot calibration.
fs_ready_ok=0
if echo 1 > /sys/kernel/cnss/fs_ready 2>>"$LOG"; then
    fs_ready_ok=1
    log "fs_ready written"
else
    log "cannot write fs_ready; cold-boot calibration has not started"
fi

# The MAC loader.
setprop ctl.start macloader

# Use the once-per-boot driver load after the calibration handshake.
load_pid=""
if [ "$fs_ready_ok" != 1 ]; then
    # Nothing was loaded, so no interface is coming and the 90 s wait below
    # would only delay the audio stack. Stop the wrapper so the backend's next
    # enable retries the bring-up instead of finding the service "running".
    log "not loading the driver: the calibration handshake did not happen;"
    log "Wi-Fi can be enabled again without rebooting the recovery"
    setprop ctl.stop wpa_supplicant
    skip_wlan0_wait=1
elif [ -e /dev/wlan ]; then
    ( echo ON > /dev/wlan ) 2>>"$LOG" &
    load_pid=$!
    log "driver load requested in pid $load_pid"
else
    log "no /dev/wlan node; the driver cannot be asked to load"
    setprop ctl.stop wpa_supplicant
    skip_wlan0_wait=1
fi

# Wait as long as the supplicant wrapper for the interface to appear.
i=0
while [ "$skip_wlan0_wait" = 0 ] && [ ! -e /sys/class/net/wlan0 ] && [ "$i" -lt 900 ]; do
    sleep 0.1
    i=$((i + 1))
done

# A child that is still alive after the wait means the firmware boot has not
# returned yet; otherwise report how the write ended.
if [ -n "$load_pid" ]; then
    if kill -0 "$load_pid" 2>/dev/null; then
        log "driver load child $load_pid is still running"
    else
        wait "$load_pid" 2>/dev/null
        load_status=$?
        log "driver load child $load_pid exited with status $load_status"
    fi
fi

if [ ! -e /sys/class/net/wlan0 ]; then
    log "wlan0 did not appear; continuing without the radio"
else
    log "wlan0 appeared after $((i * 100))ms"
    if ifconfig wlan0 up 2>>"$LOG"; then
        log "wlan0 up"
    else
        log "cannot bring wlan0 up"
    fi
fi

start_audio_stack

log "done"

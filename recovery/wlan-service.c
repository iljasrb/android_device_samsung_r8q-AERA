/* SPDX-License-Identifier: Apache-2.0 */

#define _GNU_SOURCE

#include <android/log.h>
#include <errno.h>
#include <private/android_filesystem_config.h>
#include <sched.h>
#include <stdint.h>
#include <string.h>
#include <sys/capability.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <unistd.h>

#define CAP_BIT(cap) (UINT32_C(1) << (cap))

static int fail(const char *operation) {
    __android_log_print(ANDROID_LOG_ERROR, "wlan-service", "%s: %s", operation, strerror(errno));
    return 1;
}

static int drop_privileges(uid_t uid, uint32_t mask) {
    struct __user_cap_header_struct header = {.version = _LINUX_CAPABILITY_VERSION_3};
    struct __user_cap_data_struct caps[2] = {
        {.effective = mask, .permitted = mask, .inheritable = mask},
        {0},
    };

    // Init sets the primary and supplementary groups. Only preserve the
    // capabilities that the vendor program had before adding the mount setup.
    if (prctl(PR_SET_KEEPCAPS, 1, 0, 0, 0) || setresuid(uid, uid, uid) ||
        capset(&header, caps)) {
        return fail("set WLAN service credentials");
    }
    for (unsigned int cap = 0; cap < 32; ++cap) {
        if ((mask & CAP_BIT(cap)) && prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, cap, 0, 0)) {
            return fail("preserve WLAN capability across exec");
        }
    }
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) {
        return fail("set WLAN no-new-privileges");
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        errno = EINVAL;
        return fail("expected a WLAN service name");
    }

    // A mount or unmount of userdata in recovery must never propagate into a
    // daemon's namespace. Each service sees the same RAM-backed state folder.
    if (unshare(CLONE_NEWNS) || mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL)) {
        return fail("isolate WLAN userdata");
    }
    // The namespace starts as a copy of recovery's mounts, and a copy of a mount
    // keeps its filesystem busy: e2fsprogs then refuses to format the partition as
    // "in use by the system", even with -F, for as long as a daemon runs. A wipe
    // runs in recovery's own namespace, so it cannot release these itself. The
    // daemons read none of them, so drop the ones recovery formats before the RAM
    // copy goes over /data. A path recovery had not mounted answers ENOENT and is
    // already free.
    static const char *const recovery_formats[] = {"/cache", "/metadata", "/external_sd", "/data"};
    for (size_t i = 0; i < sizeof(recovery_formats) / sizeof(recovery_formats[0]); ++i)
        umount2(recovery_formats[i], MNT_DETACH);
    if (mount("/tmp/aera-wlan-data", "/data", NULL, MS_BIND, NULL)) {
        return fail("isolate WLAN userdata");
    }

    if (strcmp(argv[1], "cnss") == 0) {
        if (drop_privileges(AID_SYSTEM, CAP_BIT(CAP_NET_ADMIN))) return 1;
        execl("/system/bin/wlan-cnss-daemon", "cnss-daemon", "-n", "-l", (char *)NULL);
    } else if (strcmp(argv[1], "macloader") == 0) {
        if (drop_privileges(AID_WIFI,
                            CAP_BIT(CAP_NET_ADMIN) | CAP_BIT(CAP_NET_RAW) | CAP_BIT(CAP_SYS_MODULE))) {
            return 1;
        }
        execl("/system/bin/wlan-macloader", "macloader", (char *)NULL);
    } else if (strcmp(argv[1], "supplicant") == 0) {
        execl("/system/bin/sh", "sh", "/system/bin/wpa-supplicant.sh", (char *)NULL);
    } else {
        errno = EINVAL;
    }
    return fail(argv[1]);
}

#!/bin/sh
# ---------------------------------------------------------------------------
# smb3_boot_hook.sh - installed as <SMB3_ROOT>/bin/boot_hook.sh and invoked
# from /mnt/Flash/boot.sh by the TC_SMB3 marker block on EVERY boot.
#
# IMPORTANT (physical-reboot fix, design doc Appendix A): diskd - which
# serves the `acp rpc diskd.useVolume` call that mounts dkN - is started by
# the LATER `exec /mnt/Flash/service manager`. Therefore the marker launches
# this hook IN THE BACKGROUND; a synchronous call here would deadlock
# (hook waits for diskd -> manager never starts -> diskd never exists).
#
# New sequence:
#   0) idempotency -> 1) bounded wait for dkN -> 2) runtime + compile-time
#   dirs -> 3) render config -> 4) POST-mounted wcifsfs pkill/guard ->
#   5) start smbd in place on dkN (one retry) -> 6) verify OUR smbd owns 445.
#
# The guard is deliberately AFTER the volume is ready and after manager has
# initialised its native daemons; installing it earlier gets overwritten.
#
# Deliberately `set -u` WITHOUT `-e`: a failed step must never abort the
# original TimeCapsuleSMB boot chain (the marker block is also `|| true`).
# All diagnostics go to stdout; the marker redirects them to tmpfs
# /mnt/Memory/tc_smb3_hook.log for QA forensics.
# ---------------------------------------------------------------------------
set -u
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

# The device has no dirname/awk. Pure POSIX shell dirname via ${0%/*}.
case "$0" in
    */*) sm3_script_dir=${0%/*}; [ -n "${sm3_script_dir}" ] || sm3_script_dir=/ ;;
    *)   sm3_script_dir=. ;;
esac
SCRIPT_DIR=$(CDPATH= cd -- "${sm3_script_dir}" && pwd)
. "${SCRIPT_DIR}/smb3_paths.sh"
. "${SCRIPT_DIR}/smb3_common.sh"

sm3_log() {
    printf '%s %s\n' "$(date -u '+%H:%M:%S' 2>/dev/null)" "$*"
}

# 0) Idempotency: our own smbd already owns 445 -> nothing to do.
if smbd_owns_445 "${PIDFILE}"; then
    sm3_log "already serving; exit"
    exit 0
fi

# 1) Bounded wait for dkN. We are running in the background, so waiting here
#    does NOT block boot.sh's `exec service manager`. Keep the INNER retry
#    short and let the OUTER loop control the total (~30 x 2s = 60s).
MOUNT_RETRIES=1
VOL=''
i=0
while [ "${i}" -lt 30 ]; do
    if VOL=$(mount_data_volume 2>/dev/null) && [ -n "${VOL}" ]; then
        break
    fi
    i=$((i + 1))
    sleep 2
done
if [ -z "${VOL}" ]; then
    sm3_log "FATAL: dkN not mounted after ~60s"
    exit 1
fi
sm3_log "volume ready: ${VOL}"

# 2) Runtime dirs in tmpfs, plus the compile-time paths smbd 4.25 needs.
#    The device's root filesystem is reset from firmware on EVERY boot;
#    without /root/tc-netbsd7/var/run/ncalrpc smbd aborts with
#    "Failed to create pipe directory ... No such file or directory".
#    Best effort only: our smb.conf redirects state to tmpfs anyway.
mkdir -p "${RUNTIME_DIR}" "${RUNTIME_STATE}" "${RUNTIME_DIR}/private" 2>/dev/null || {
    sm3_log "FATAL: cannot create runtime dirs under ${RUNTIME_DIR}"
    exit 1
}
for sm3_d in log run/ncalrpc locks cache lib spool; do
    mkdir -p "/root/tc-netbsd7/var/${sm3_d}" 2>/dev/null || true
done
mkdir -p /root/tc-netbsd7/etc 2>/dev/null || true

# 3) Render the persistent Flash template into tmpfs, with this boot's path.
render_smb_conf "${TEMPLATE}" "${RENDERED}" "${VOL}" || {
    sm3_log "FATAL: cannot render ${RENDERED}"
    exit 1
}

# 4) POST-MOUNTED suppression of wcifsfs. Both steps are best effort. This
#    MUST run after the volume is ready and after manager has done its native
#    daemon initialisation, otherwise manager overwrites our guard.
pkill_wcifsfs || sm3_log "WARN pkill wcifsfs failed"
install_wcifsfs_guard || sm3_log "WARN guard install failed"

# 5) Start smbd from the disk, NOT from Flash (10 MB would never fit) and NOT
#    staged into tmpfs (would worsen TDB NO_MEMORY panics). If wcifsfs won
#    the race for 445, re-kill it and retry once.
SMBD_BIN="${VOL}/.samba4/smbd"
if [ ! -x "${SMBD_BIN}" ]; then
    sm3_log "FATAL: smbd missing or not executable: ${SMBD_BIN}"
    exit 1
fi
"${SMBD_BIN}" -s "${RENDERED}" -D >/dev/null 2>&1 || {
    sm3_log "WARN smbd start failed; retry after re-killing wcifsfs"
    pkill_wcifsfs || true
    "${SMBD_BIN}" -s "${RENDERED}" -D >/dev/null 2>&1 || {
        sm3_log "FATAL smbd retry failed"
        exit 1
    }
}

# 6) Verify OUR smbd owns 445, not merely "something is listening" - a
#    surviving wcifsfs would otherwise be misread as success.
i=0
while [ "${i}" -lt 15 ]; do
    if smbd_owns_445 "${PIDFILE}"; then
        sm3_log "OK 445 owned by smbd"
        exit 0
    fi
    i=$((i + 1))
    sleep 1
done
sm3_log "FATAL 445 not owned by smbd"
exit 1

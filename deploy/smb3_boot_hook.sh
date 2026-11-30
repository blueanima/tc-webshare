#!/bin/sh
# ---------------------------------------------------------------------------
# smb3_boot_hook.sh - installed as <SMB3_ROOT>/bin/boot_hook.sh and invoked
# from /mnt/Flash/boot.sh by the TC_SMB3 marker block on EVERY boot.
#
# Sequence (see docs/smb3-cutover-design.md §2.5):
#   idempotency -> pkill/guard wcifsfs -> mount dkN -> render smb.conf to
#   tmpfs -> exec the 10 MB smbd IN PLACE on dkN -> verify port 445.
#
# Deliberately `set -u` WITHOUT `-e`: a failed step must never abort the
# original TimeCapsuleSMB boot chain (the marker block is also `|| true`).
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

# 0) Idempotency: our own smbd already owns 445 -> nothing to do.
if smbd_owns_445 "${PIDFILE}"; then
    exit 0
fi

# 1) Suppress wcifsfs. Both steps are best effort: pkill alone can still let
#    smbd take 445 if the guard cannot be written (e.g. read-only /sbin).
pkill_wcifsfs || warn "pkill wcifsfs failed (continuing)"
install_wcifsfs_guard || warn "wcifsfs guard failed (continuing)"

# 2) Make sure the data disk is mounted before touching the smbd binary.
#    dkN numbering changes; mount_data_volume prints the resolved volume.
VOL=$(mount_data_volume 2>/dev/null) || { warn "no data volume could be mounted"; exit 1; }
[ -n "${VOL}" ] || { warn "empty data volume"; exit 1; }

# 3) Render the persistent Flash template into tmpfs, with this boot's path.
mkdir -p "${RUNTIME_DIR}" "${RUNTIME_STATE}" "${RUNTIME_DIR}/private" 2>/dev/null || {
    warn "cannot create runtime dirs under ${RUNTIME_DIR}"; exit 1;
}

# 3b) smbd 4.25 carries compile-time default paths under /root/tc-netbsd7
#     (logs, the ncalrpc pipe directory, locks, etc.). The device's root
#     filesystem is reset from firmware on EVERY boot, so these directories
#     vanish. Without them smbd aborts with "Failed to create pipe directory
#     /root/tc-netbsd7/var/run/ncalrpc - No such file or directory" and port
#     445 never opens. This was found on the FIRST PHYSICAL REBOOT in the
#     real-device cutover (the benchmark worked only because those paths
#     had been created by hand). Best effort: a failure here must not stop
#     the hook, since our smb.conf redirects state to tmpfs anyway.
for sm3_d in log run/ncalrpc locks cache lib spool; do
    mkdir -p "/root/tc-netbsd7/var/${sm3_d}" 2>/dev/null || true
done
mkdir -p /root/tc-netbsd7/etc 2>/dev/null || true

render_smb_conf "${TEMPLATE}" "${RENDERED}" "${VOL}" || {
    warn "cannot render ${RENDERED}"; exit 1;
}

# 4) Start smbd from the disk, NOT from Flash (10 MB would never fit) and NOT
#    staged into tmpfs (would worsen TDB NO_MEMORY panics). After exec the
#    code pages stay resident even if the disk later unmounts when idle.
SMBD_BIN="${VOL}/.samba4/smbd"
if [ ! -x "${SMBD_BIN}" ]; then
    warn "smbd binary missing or not executable: ${SMBD_BIN}"
    exit 1
fi
"${SMBD_BIN}" -s "${RENDERED}" -D >/dev/null 2>&1 || {
    warn "smbd failed to start from ${SMBD_BIN}"; exit 1;
}

# 5) Verify 445 within 10 seconds.
i=0
while [ "${i}" -lt 10 ]; do
    if port_listening 445; then
        exit 0
    fi
    i=$((i + 1))
    sleep 1
done
warn "port 445 did not open within 10 seconds"
exit 1

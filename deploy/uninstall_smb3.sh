#!/bin/sh
# ---------------------------------------------------------------------------
# uninstall_smb3.sh - idempotent rollback of the persistent SMB3 cutover.
#
# Guarantees:
#   * Only the TC_SMB3 marker block is removed from boot.sh; every remaining
#     line is compared with state/boot.nonweb (install-time snapshot).
#   * Every process kill is preceded by `ps -p <pid> -o args=` ownership
#     verification. wcifsnd, diskd, ACPd and the Web package are untouched.
#   * /sbin/wcifsfs is restored by REMOVING our guard (rootfs resets at the
#     next reboot anyway); a foreign binary at that path is never deleted.
#
# After rollback, reboot to let ACPd re-launch the native wcifsfs/SMB1 share.
# No credentials are read or written.
#
# Copyright (C) 2026 tc-webshare contributors - GPL-3.0-or-later.
# ---------------------------------------------------------------------------
set -eu
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

case "$0" in
    */*) tc_script_dir=${0%/*}; [ -n "${tc_script_dir}" ] || tc_script_dir=/ ;;
    *)   tc_script_dir=. ;;
esac
SCRIPT_DIR=$(CDPATH= cd -- "${tc_script_dir}" && pwd)
PKG_ROOT=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)
. "${PKG_ROOT}/deploy/smb3_common.sh"

ROOT_DIR=${TC_ROOT_DIR:-/mnt/Flash/.tc_smb3}
BOOT_SH=${TC_BOOT_SH:-/mnt/Flash/boot.sh}
RUNTIME_DIR=${TC_RUNTIME_DIR:-/mnt/Memory/samba4}
RUNTIME_STATE=${RUNTIME_DIR}/var
PIDFILE=${RUNTIME_STATE}/smbd.pid
STATE_DIR=${ROOT_DIR}/state
NONWEB_SNAPSHOT=${STATE_DIR}/boot.nonweb

validate_override SBIN_DIR "${SBIN_DIR}" /sbin
validate_override LIBEXEC_DIR "${LIBEXEC_DIR}" /usr/libexec
validate_override RUNTIME_DIR "${RUNTIME_DIR}" /mnt/Memory/samba4

require_cmds

say "=== tc-webshare-smb3 uninstall: preflight ==="
guard_path ROOT_DIR "${ROOT_DIR}"
[ -f "${BOOT_SH}" ] || die "boot.sh missing: ${BOOT_SH}"

sm3_markers=$(marker_count "${BOOT_SH}")
[ "${sm3_markers}" -eq 0 ] || [ "${sm3_markers}" -eq 2 ] ||
    die "boot.sh has ${sm3_markers} TC_SMB3 markers (expected 0 or 2); refusing to edit"

if [ ! -d "${ROOT_DIR}" ] && [ "${sm3_markers}" -eq 0 ]; then
    say "already clean: no ${ROOT_DIR} and no TC_SMB3 marker in boot.sh"
    if port_listening 445; then
        warn "port 445 is still listening (owner not managed by this package)"
    fi
    say "ROLLBACK OK (no changes needed)"
    exit 0
fi

# Scratch in RAM tmpfs (or /tmp rehearsal), never on synchronous Flash.
TMP_SCRATCH=${RUNTIME_DIR}/.tc_smb3_scratch
mkdir -p "${TMP_SCRATCH}" || die "cannot create scratch dir ${TMP_SCRATCH}"
TMP_NONWEB=${TMP_SCRATCH}/boot.nonweb.uninstall.$$
TMP_BOOT=${TMP_SCRATCH}/boot.uninstall.$$
nonweb_file "${BOOT_SH}" "${TMP_NONWEB}"

# --- 1. Stop smbd; every kill is ownership-verified ----------------------
stop_smbd() {
    if [ -f "${PIDFILE}" ]; then
        stored_pid=$(cat "${PIDFILE}" 2>/dev/null || true)
        case "${stored_pid}" in
            ''|*[!0-9]*) warn "smbd pidfile has no usable PID; skipping pidfile kill" ;;
            *)
                if sm3_kill -0 "${stored_pid}" 2>/dev/null; then
                    stored_args=$("${PS_BIN}" -p "${stored_pid}" -o args= 2>/dev/null || true)
                    case "${stored_args}" in
                        *smbd*)
                            sm3_kill "${stored_pid}" 2>/dev/null || true
                            i=0
                            while [ "${i}" -lt 10 ] && sm3_kill -0 "${stored_pid}" 2>/dev/null; do
                                i=$((i + 1))
                                sleep 1
                            done
                            if sm3_kill -0 "${stored_pid}" 2>/dev/null; then
                                die "smbd PID ${stored_pid} did not stop; resolve manually"
                            fi
                            say "stopped our smbd (PID ${stored_pid})" ;;
                        *) warn "PID ${stored_pid} failed ps ownership check; not killing" ;;
                    esac
                else
                    say "stored smbd PID ${stored_pid} is not running"
                fi
                ;;
        esac
    else
        say "no smbd pidfile found"
    fi

    # Second pass: any remaining .samba4/smbd worker not covered by the
    # pidfile. Enumeration via ps (no pgrep); still verify args before kill.
    "${PS_BIN}" -A -o pid= -o args= 2>/dev/null | ( failed=0
        while IFS= read -r smb_line; do
            set -- ${smb_line}
            [ "$#" -ge 2 ] || continue
            smb_pid=$1
            shift
            smb_args=$*
            case "${smb_pid}" in
                ''|*[!0-9]*) continue ;;
            esac
            case "${smb_args}" in
                */.samba4/smbd*)
                    if sm3_kill -0 "${smb_pid}" 2>/dev/null; then
                        sm3_kill "${smb_pid}" 2>/dev/null || { warn "cannot stop smbd PID ${smb_pid}"; failed=1; }
                    fi
                    ;;
            esac
        done
        [ "${failed}" -eq 0 ]
    ) || die "could not stop every verified smbd worker"
}
stop_smbd

# --- 2. Remove only the TC_SMB3 block, then verify line-by-line ----------
if [ "${sm3_markers}" -eq 2 ]; then
    nonweb_file "${BOOT_SH}" "${TMP_BOOT}"
    chmod u+w "${BOOT_SH}" || die "chmod u+w ${BOOT_SH} failed"
    cp "${TMP_BOOT}" "${BOOT_SH}" || die "failed to restore boot.sh"
    chmod u-w "${BOOT_SH}" || die "chmod u-w ${BOOT_SH} failed"
    say "TC_SMB3 marker block removed from boot.sh"
else
    say "no TC_SMB3 marker block in boot.sh; skipping edit"
fi
[ "$(marker_count "${BOOT_SH}")" -eq 0 ] || die "TC_SMB3 markers still present after cleanup"

if [ -f "${NONWEB_SNAPSHOT}" ]; then
    text_files_equal "${TMP_NONWEB}" "${NONWEB_SNAPSHOT}" ||
        die "boot.sh non-SMB3 lines differ from install-time snapshot"
    say "boot.sh non-SMB3 lines match install-time snapshot"
else
    nonweb_file "${BOOT_SH}" "${TMP_NONWEB}.after"
    text_files_equal "${TMP_NONWEB}" "${TMP_NONWEB}.after" ||
        die "boot.sh non-SMB3 content changed during cleanup"
    say "boot.sh non-SMB3 lines unchanged (no snapshot available)"
    rm -f "${TMP_NONWEB}.after"
fi

# --- 3. Remove the managed tree (user data on dkN is NEVER touched) -------
say "=== removing managed tree ${ROOT_DIR} ==="
rm -rf "${ROOT_DIR}" || die "cannot remove ${ROOT_DIR}"
rm -f "${RUNTIME_DIR}/smb.conf" 2>/dev/null || true
say "managed tree removed; data under /Volumes/dkN/share/smb3 untouched"

# --- 4. Remove ONLY our wcifsfs guard; keep native binary intact ---------
if guard_file_is_ours "${SBIN_DIR}/wcifsfs"; then
    rm -f "${SBIN_DIR}/wcifsfs" || warn "cannot remove ${SBIN_DIR}/wcifsfs guard (reboot will reset rootfs)"
    say "removed no-op wcifsfs guard; reboot restores native wcifsfs"
else
    say "no managed wcifsfs guard at ${SBIN_DIR}/wcifsfs (left untouched)"
fi
if guard_file_is_ours "${LIBEXEC_DIR}/wcifsfs"; then
    rm -f "${LIBEXEC_DIR}/wcifsfs" || warn "cannot remove ${LIBEXEC_DIR}/wcifsfs guard"
fi
rm -f "${TMP_NONWEB}" "${TMP_BOOT}"

# --- 5. Verification ------------------------------------------------------
say "=== rollback verification ==="
[ -f "${BOOT_SH}" ] || die "verification failed: boot.sh missing"
[ "$(marker_count "${BOOT_SH}")" -eq 0 ] || die "verification failed: TC_SMB3 markers remain"
[ ! -d "${ROOT_DIR}" ] || die "verification failed: managed tree remains"
say "OK: boot.sh has no TC_SMB3 markers; managed tree gone"
if port_listening 445; then
    say "NOTE: 445 still listening (native SMB will own it after reboot)"
else
    warn "445 is not listening yet; reboot to let ACPd restore native SMB1"
fi
if port_listening 139; then
    say "OK: 139 listening"
else
    warn "139 not listening (TimeCapsuleSMB state unchanged by this script)"
fi
say "ROLLBACK OK - reboot recommended to restore the native SMB1 share"

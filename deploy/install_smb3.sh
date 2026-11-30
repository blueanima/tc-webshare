#!/bin/sh
# ---------------------------------------------------------------------------
# install_smb3.sh - deploy a persistent SMB3 share on an AirPort Time Capsule.
#
# HARD PRECONDITION: tc-webshare (bozohttpd) must ALREADY be uninstalled.
#   deploy/uninstall.sh verifies boot.sh line-by-line against its snapshot;
#   inserting TC_SMB3 markers first would corrupt that Web rollback path.
#   This script refuses to run while TC_WEBSHARE markers are present.
#
# Order (docs/smb3-cutover-design.md §2.6):
#   ① uninstall Web -> ② this script: Flash tree + TC_SMB3 marker + start smbd.
# Nothing here touches tcapsulesmb.conf, /mnt/Flash/service, /etc/cifs/*,
# diskd or the wcifsnd guard. No credentials are ever written.
#
# Usage (on the device):
#   ./deploy/install_smb3.sh
# Host rehearsal (all managed paths redirected under /tmp):
#   TC_ALLOW_REHEARSAL=1 TC_ROOT_DIR=/tmp/.../Flash/.tc_smb3 ...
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

# --refresh-marker only rewrites the boot.sh managed block. It deliberately
# skips artifact install, volume mount and smbd restart: used on a device
# that already runs SMB3 but still carries the old SYNCHRONOUS marker.
REFRESH_MARKER=0
case "${1:-}" in
    "") ;;
    --refresh-marker) REFRESH_MARKER=1 ;;
    -h|--help) say "usage: $0 [--refresh-marker]"; exit 0 ;;
    *) die "unknown argument: $1 (usage: $0 [--refresh-marker])" ;;
esac

# --- configurable paths (env overrides are rehearsal-only, validated below)
ROOT_DIR=${TC_ROOT_DIR:-/mnt/Flash/.tc_smb3}
BIN_DIR=${ROOT_DIR}/bin
ETC_DIR=${ROOT_DIR}/etc
STATE_DIR=${ROOT_DIR}/state
BOOT_SH=${TC_BOOT_SH:-/mnt/Flash/boot.sh}
FLASH_DIR=${TC_FLASH_DIR:-/mnt/Flash}
RUNTIME_DIR=${TC_RUNTIME_DIR:-/mnt/Memory/samba4}
MIN_FLASH_KB=${TC_MIN_FLASH_KB:-32}
HOOK_SRC=${PKG_ROOT}/deploy/smb3_boot_hook.sh
COMMON_SRC=${PKG_ROOT}/deploy/smb3_common.sh
PATHS_SRC=${PKG_ROOT}/deploy/smb3_paths.sh.in
TEMPLATE_SRC=${PKG_ROOT}/deploy/smb.conf.template

TEMPLATE=${ETC_DIR}/smb.conf.template
RENDERED=${RUNTIME_DIR}/smb.conf
RUNTIME_STATE=${RUNTIME_DIR}/var
PIDFILE=${RUNTIME_STATE}/smbd.pid
MANIFEST=${STATE_DIR}/manifest
NONWEB_SNAPSHOT=${STATE_DIR}/boot.nonweb
BOOT_HOOK=${BIN_DIR}/boot_hook.sh
SM3_LOG=/mnt/Memory/tc_smb3_hook.log

# The marker must launch the hook IN THE BACKGROUND: diskd (needed by acp
# diskd.useVolume) is started by the LATER `exec service manager`, so a
# synchronous hook waits forever and blocks manager from ever starting.
# Whole block stays inside the same TC_SMB3 markers and is `|| true`.
make_marker_block() {
    mmb_out=$1
    {
        printf '%s\n' "${SMB3_MARK_BEGIN}"
        printf '%s\n' '# tc-webshare-smb3: persistent SMB3 share; managed block, do not edit by hand.'
        printf '%s\n' '# Must stay BEFORE "boot: starting native manager" / the final exec.'
        printf '%s\n' '# diskd (needed by acp diskd.useVolume) is started by the LATER'
        printf '%s\n' '# `service manager`, so the hook MUST run in the background: a synchronous'
        printf '%s\n' '# call here deadlocks. boot.sh runs under set -eu; whole block is || true.'
        printf '%s\n' '{'
        printf 'if [ -x %s ]; then\n' "${BOOT_HOOK}"
        printf '%s\n' '    SM3_LOG=/mnt/Memory/tc_smb3_hook.log'
        printf '%s\n' '    [ -d /mnt/Memory ] || SM3_LOG=/dev/null'
        printf '    nohup /bin/sh %s >>"${SM3_LOG}" 2>&1 &\n' "${BOOT_HOOK}"
        printf '%s\n' 'fi'
        printf '%s\n' '} || true'
        printf '%s\n' "${SMB3_MARK_END}"
    } > "${mmb_out}"
}

validate_override SBIN_DIR "${SBIN_DIR}" /sbin
validate_override LIBEXEC_DIR "${LIBEXEC_DIR}" /usr/libexec
validate_override FLASH_DIR "${FLASH_DIR}" /mnt/Flash
validate_override RUNTIME_DIR "${RUNTIME_DIR}" /mnt/Memory/samba4

require_cmds

say "=== tc-webshare-smb3 install: preflight ==="
guard_path ROOT_DIR "${ROOT_DIR}"
[ -f "${BOOT_SH}" ] || die "boot.sh not found: ${BOOT_SH}"
for src in "${HOOK_SRC}" "${COMMON_SRC}" "${PATHS_SRC}" "${TEMPLATE_SRC}"; do
    [ -f "${src}" ] || die "missing install source: ${src}"
done
case "${MIN_FLASH_KB}" in
    ''|*[!0-9]*) die "TC_MIN_FLASH_KB must be a number: ${MIN_FLASH_KB}" ;;
esac

# --- 1. HARD precondition: Web must already be gone ----------------------
web_markers=$(web_marker_count "${BOOT_SH}")
[ "${web_markers}" -eq 0 ] ||
    die "TC_WEBSHARE markers still present (count=${web_markers}); run deploy/uninstall.sh FIRST (reason: Web rollback checks boot.sh line-by-line)"

sm3_markers=$(marker_count "${BOOT_SH}")
[ "${sm3_markers}" -eq 0 ] || [ "${sm3_markers}" -eq 2 ] ||
    die "boot.sh has ${sm3_markers} TC_SMB3 markers (expected 0 or 2); repair manually"
if [ "${sm3_markers}" -eq 2 ]; then
    UPDATE_MODE=1
    [ -d "${ROOT_DIR}" ] || die "TC_SMB3 marker exists but ${ROOT_DIR} is missing"
    say "state: already installed -> update mode (boot.sh will not be rewritten)"
else
    UPDATE_MODE=0
    say "state: fresh install (Web already uninstalled: TC_WEBSHARE=0)"
fi

# --- 1b. --refresh-marker: swap an old synchronous block for the new
#         asynchronous one WITHOUT touching the managed tree or smbd.
if [ "${REFRESH_MARKER}" -eq 1 ]; then
    [ "${sm3_markers}" -eq 2 ] ||
        die "--refresh-marker requires exactly two TC_SMB3 markers (got ${sm3_markers}); run a normal install first"
    say "=== refreshing TC_SMB3 marker block (async) in ${BOOT_SH} ==="
    TMP_SCRATCH=${RUNTIME_DIR}/.tc_smb3_scratch
    mkdir -p "${TMP_SCRATCH}" || die "cannot create scratch dir ${TMP_SCRATCH}"
    R_NONWEB=${TMP_SCRATCH}/boot.nonweb.refresh.$$
    R_BLOCK=${TMP_SCRATCH}/boot.block.refresh.$$
    R_BOOT=${TMP_SCRATCH}/boot.refresh.$$
    R_NONWEB_NEW=${TMP_SCRATCH}/boot.nonweb.refresh.new.$$
    nonweb_file "${BOOT_SH}" "${R_NONWEB}"
    make_marker_block "${R_BLOCK}"
    # Insert into the ALREADY STRIPPED content: inserting into the original
    # would leave the old managed block in place and duplicate it.
    insert_marker_block "${R_NONWEB}" "${R_BLOCK}" "${R_BOOT}"
    nonweb_file "${R_BOOT}" "${R_NONWEB_NEW}"
    text_files_equal "${R_NONWEB}" "${R_NONWEB_NEW}" ||
        die "refresh would change non-SMB3 boot.sh lines; aborting"
    if [ -f "${NONWEB_SNAPSHOT}" ]; then
        text_files_equal "${R_NONWEB}" "${NONWEB_SNAPSHOT}" ||
            die "boot.sh non-SMB3 lines differ from install-time snapshot; aborting"
    fi
    [ "$(marker_count "${R_BOOT}")" -eq 2 ] ||
        die "refreshed boot.sh does not contain exactly two TC_SMB3 markers"
    chmod u+w "${BOOT_SH}" || die "chmod u+w ${BOOT_SH} failed"
    cp "${R_BOOT}" "${BOOT_SH}" || die "failed to write ${BOOT_SH}"
    chmod u-w "${BOOT_SH}" || die "chmod u-w ${BOOT_SH} failed"
    [ "$(marker_count "${BOOT_SH}")" -eq 2 ] ||
        die "marker refresh failed (expected exactly two markers after write)"
    rm -f "${R_NONWEB}" "${R_BLOCK}" "${R_BOOT}" "${R_NONWEB_NEW}"
    say "TC_SMB3 marker refreshed to async mode; managed tree and running smbd untouched"
    say "REFRESH OK - next reboot will launch the hook in the background"
    exit 0
fi

# --- 2. Flash space gate: only small files go to Flash -------------------
if [ -d "${FLASH_DIR}" ]; then
    flash_avail=$(df_avail_kb "${FLASH_DIR}" 2>/dev/null || true)
    if [ -n "${flash_avail}" ]; then
        [ "${flash_avail}" -ge "${MIN_FLASH_KB}" ] ||
            die "only ${flash_avail} KiB free on ${FLASH_DIR}; need >= ${MIN_FLASH_KB} KiB"
        say "Flash free: ${flash_avail} KiB (minimum ${MIN_FLASH_KB} KiB)"
    else
        warn "cannot determine Flash free space (df -k unavailable?)"
    fi
fi

# --- 3. Mount the data volume; the 10 MB smbd stays there in place -------
VOL=$(mount_data_volume 2>/dev/null) || die "cannot mount any of: ${DATA_VOLUMES}"
SMBD_SRC="${VOL}/.samba4/smbd"
[ -x "${SMBD_SRC}" ] || die "smbd binary missing on data volume: ${SMBD_SRC}"
say "data volume: ${VOL} (smbd executed in place, never copied to Flash)"

# --- 4. Scratch + snapshot of non-SMB3 boot.sh lines ---------------------
# Scratch lives in RAM tmpfs (or a /tmp rehearsal dir), never on synchronous
# Flash: line-by-line writes there would fsync on every line.
TMP_SCRATCH=${RUNTIME_DIR}/.tc_smb3_scratch
mkdir -p "${TMP_SCRATCH}" || die "cannot create scratch dir ${TMP_SCRATCH}"
TMP_NONWEB=${TMP_SCRATCH}/boot.nonweb.new.$$
TMP_BLOCK=${TMP_SCRATCH}/boot.block.$$
TMP_BOOT=${TMP_SCRATCH}/boot.new.$$
mkdir -p "${STATE_DIR}" || die "cannot create ${STATE_DIR}"

nonweb_file "${BOOT_SH}" "${TMP_NONWEB}"
[ -s "${TMP_NONWEB}" ] || die "cannot compute non-SMB3 boot.sh content"
if [ "${UPDATE_MODE}" -eq 1 ] && [ -f "${NONWEB_SNAPSHOT}" ]; then
    text_files_equal "${TMP_NONWEB}" "${NONWEB_SNAPSHOT}" ||
        die "boot.sh non-SMB3 lines differ from install-time snapshot before update"
fi

# --- 5. Install the (small) managed tree ---------------------------------
say "=== installing SMB3 managed tree at ${ROOT_DIR} ==="
mkdir -p "${BIN_DIR}" "${ETC_DIR}" "${STATE_DIR}"
cp -f "${HOOK_SRC}" "${BOOT_HOOK}" || die "cannot install boot hook"
cp -f "${COMMON_SRC}" "${BIN_DIR}/smb3_common.sh" || die "cannot install common helpers"
cp -f "${TEMPLATE_SRC}" "${TEMPLATE}" || die "cannot install smb.conf template"
chmod 0755 "${BOOT_HOOK}"
chmod 0644 "${BIN_DIR}/smb3_common.sh" "${TEMPLATE}"

# Bake paths into smb3_paths.sh. The candidate dkN LIST (not one fixed dkN)
# is baked, because the actual volume is re-resolved on every boot.
case "${ROOT_DIR}${RUNTIME_DIR}${SBIN_DIR}${LIBEXEC_DIR}${VOLUMES_BASE}${DATA_VOLUMES}" in
    *'&'*|*'|'*|*'\'*) die "managed paths contain sed-unsafe characters" ;;
esac
sed -e "s|{{SMB3_ROOT}}|${ROOT_DIR}|g" \
    -e "s|{{RUNTIME_DIR}}|${RUNTIME_DIR}|g" \
    -e "s|{{SBIN_DIR}}|${SBIN_DIR}|g" \
    -e "s|{{LIBEXEC_DIR}}|${LIBEXEC_DIR}|g" \
    -e "s|{{VOLUMES_BASE}}|${VOLUMES_BASE}|g" \
    -e "s|{{DATA_VOLUMES}}|${DATA_VOLUMES}|g" \
    "${PATHS_SRC}" > "${BIN_DIR}/smb3_paths.sh" || die "cannot render ${BIN_DIR}/smb3_paths.sh"
chmod 0644 "${BIN_DIR}/smb3_paths.sh"

# --- 6. Insert the TC_SMB3 marker block before the native manager --------
if [ "${UPDATE_MODE}" -eq 0 ]; then
    say "=== inserting TC_SMB3 marker block into ${BOOT_SH} ==="
    make_marker_block "${TMP_BLOCK}"
    insert_marker_block "${BOOT_SH}" "${TMP_BLOCK}" "${TMP_BOOT}"
    chmod u+w "${BOOT_SH}" || die "chmod u+w ${BOOT_SH} failed"
    cp "${TMP_BOOT}" "${BOOT_SH}" || die "failed to write ${BOOT_SH}"
    chmod u-w "${BOOT_SH}" || die "chmod u-w ${BOOT_SH} failed"
    [ "$(marker_count "${BOOT_SH}")" -eq 2 ] ||
        die "TC_SMB3 marker insertion failed (expected exactly 2 lines)"
else
    say "TC_SMB3 marker already present; boot.sh untouched"
fi

# Every non-marker line must be byte-for-byte identical to before.
nonweb_file "${BOOT_SH}" "${TMP_NONWEB}.after"
text_files_equal "${TMP_NONWEB}" "${TMP_NONWEB}.after" ||
    die "boot.sh non-SMB3 content changed; aborting"
cp "${TMP_NONWEB}" "${NONWEB_SNAPSHOT}"
chmod 0644 "${NONWEB_SNAPSHOT}"
say "boot.sh non-SMB3 lines unchanged"

# --- 7. Manifest (no credentials) ----------------------------------------
{
    printf '# tc-webshare-smb3 manifest (generated by install_smb3.sh)\n'
    printf 'marker_begin=%s\n' "${SMB3_MARK_BEGIN}"
    printf 'marker_end=%s\n' "${SMB3_MARK_END}"
    printf 'root_dir=%s\n' "${ROOT_DIR}"
    printf 'boot_sh=%s\n' "${BOOT_SH}"
    printf 'data_volume=%s\n' "${VOL}"
    printf 'smbd=%s\n' "${SMBD_SRC}"
    printf 'rendered_config=%s\n' "${RENDERED}"
    printf 'boot_mode=async\n'
    printf 'sm3_log=%s\n' "${SM3_LOG}"
    printf 'boot_nonweb_snapshot=%s\n' "${NONWEB_SNAPSHOT}"
    printf 'install_time=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf 'unknown')"
} > "${MANIFEST}"
chmod 0644 "${MANIFEST}"

# --- 8. Suppress wcifsfs, render config, start smbd and verify 445 -------
pkill_wcifsfs || warn "pkill wcifsfs failed (continuing)"
install_wcifsfs_guard || warn "wcifsfs guard failed (continuing; pkill still applied)"

mkdir -p "${RUNTIME_DIR}" "${RUNTIME_STATE}" "${RUNTIME_DIR}/private" ||
    die "cannot create runtime dirs under ${RUNTIME_DIR}"
render_smb_conf "${TEMPLATE}" "${RENDERED}" "${VOL}" || die "cannot render ${RENDERED}"

# The installed hook repeats the idempotency check and performs the actual
# start; running it here also proves the on-device path works at install time.
"${BOOT_HOOK}" >/dev/null 2>&1 || die "boot_hook.sh failed to start smbd"

verified=0
i=0
while [ "${i}" -lt 10 ]; do
    if port_listening 445; then
        verified=1
        break
    fi
    i=$((i + 1))
    sleep 1
done
[ "${verified}" -eq 1 ] || die "port 445 did not open after start"

rm -f "${TMP_NONWEB}" "${TMP_NONWEB}.after" "${TMP_BLOCK}" "${TMP_BOOT}"
say "=== install report ==="
say "managed root: ${ROOT_DIR}"
say "marker:       ${SMB3_MARK_BEGIN} ... ${SMB3_MARK_END} (count $(marker_count "${BOOT_SH}"))"
say "config:       ${TEMPLATE} -> ${RENDERED}"
say "smbd:         ${SMBD_SRC} (in place on dkN)"
say "ports:        445=LISTEN (smbd); 139 untouched"
if [ "${UPDATE_MODE}" -eq 1 ]; then
    say "already installed: updated in place"
else
    say "INSTALL OK"
fi

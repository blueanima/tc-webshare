#!/bin/sh
# ---------------------------------------------------------------------------
# smb3_rehearsal_test.sh - host-side rehearsal for the SMB3 cutover scripts.
#
# Redirects every managed path into a /tmp scratch tree, injects fake
# ps/netstat/kill/acp/smbd, and repeatedly runs install/uninstall. It proves:
#   * sh -n parses every shipped script;
#   * render_smb_conf leaves no {{...}} and no credential-looking field;
#   * install_wcifsfs_guard breaks the hard link and never writes through to
#     the shared ACPd inode;
#   * pkill_wcifsfs targets wcifsfs ONLY (never wcifsnd/ACPd);
#   * install refuses while TC_WEBSHARE markers exist;
#   * boot.sh non-marker lines are byte-identical across repeated cycles;
#   * TC_SMB3 marker count is exactly 2 after install and 0 after uninstall.
#
# No device, no network, no credentials involved.
# ---------------------------------------------------------------------------
set -eu
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

case "$0" in
    */*) tst_dir=${0%/*}; [ -n "${tst_dir}" ] || tst_dir=/ ;;
    *)   tst_dir=. ;;
esac
PKG_ROOT=$(CDPATH= cd -- "${tst_dir}/.." && pwd)
SCRIPTS="smb3_common.sh smb3_paths.sh.in smb3_boot_hook.sh install_smb3.sh uninstall_smb3.sh"

FAILURES=0
TEST_ROOT=$(mktemp -d /tmp/tc_smb3_rehearsal.XXXXXX)
printf 'rehearsal scratch: %s\n' "${TEST_ROOT}"

check() {
    ck_desc=$1
    ck_cmd=$2
    if eval "${ck_cmd}" >/dev/null 2>&1; then
        printf 'PASS: %s\n' "${ck_desc}"
    else
        printf 'FAIL: %s\n' "${ck_desc}"
        FAILURES=$((FAILURES + 1))
    fi
}

# Pure-shell scanners: the test host may have grep but the DEVICE does not,
# so keep the checks in the same idiom as the scripts under test.
file_has_text() {
    fht_file=$1
    fht_needle=$2
    while IFS= read -r fht_line || [ -n "${fht_line}" ]; do
        case "${fht_line}" in
            *"${fht_needle}"*) return 0 ;;
        esac
    done < "${fht_file}"
    return 1
}

file_has_secret_field() {
    fhs_file=$1
    while IFS= read -r fhs_line || [ -n "${fhs_line}" ]; do
        case "${fhs_line}" in
            *[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]*) return 0 ;;
        esac
    done < "${fhs_file}"
    return 1
}

count_matching_lines() {
    cml_file=$1
    cml_needle=$2
    cml_count=0
    while IFS= read -r cml_line || [ -n "${cml_line}" ]; do
        case "${cml_line}" in
            *"${cml_needle}"*) cml_count=$((cml_count + 1)) ;;
        esac
    done < "${cml_file}"
    printf '%s\n' "${cml_count}"
}

inode_of() {
    set -- $(ls -i "$1")
    printf '%s\n' "$1"
}

# First 1-based line number containing NEEDLE; 0 when absent.
line_of() {
    lo_file=$1
    lo_needle=$2
    lo_n=0
    while IFS= read -r lo_line || [ -n "${lo_line}" ]; do
        lo_n=$((lo_n + 1))
        case "${lo_line}" in
            *"${lo_needle}"*) printf '%s\n' "${lo_n}"; return 0 ;;
        esac
    done < "${lo_file}"
    printf '0\n'
}

# V3: the managed block must sit BEFORE the native-manager echo, otherwise
# boot.sh's final `exec` makes it dead code.
marker_before_manager() {
    mbm_file=$1
    mbm_begin=0
    mbm_manager=0
    while IFS= read -r mbm_line || [ -n "${mbm_line}" ]; do
        case "${mbm_line}" in
            "${SMB3_MARK_BEGIN}")
                [ "${mbm_manager}" -eq 0 ] || return 1
                mbm_begin=1 ;;
            *"starting native manager"*)
                [ "${mbm_begin}" -eq 1 ] || return 1
                mbm_manager=1 ;;
        esac
    done < "${mbm_file}"
    [ "${mbm_begin}" -eq 1 ] && [ "${mbm_manager}" -eq 1 ]
}

# --- 0. syntax ------------------------------------------------------------
for script_name in ${SCRIPTS}; do
    check "sh -n deploy/${script_name}" "sh -n '${PKG_ROOT}/deploy/${script_name}'"
done

# --- 1. scratch tree ------------------------------------------------------
FLASH=${TEST_ROOT}/Flash
MEMORY=${TEST_ROOT}/Memory
VOLUMES=${TEST_ROOT}/Volumes
VOL=${VOLUMES}/dk2
SBIN=${TEST_ROOT}/sbin
LIBEXEC=${TEST_ROOT}/libexec
FAKEBIN=${TEST_ROOT}/fakebin
BOOT_SH=${FLASH}/boot.sh
MANAGED=${FLASH}/.tc_smb3
mkdir -p "${FLASH}" "${MEMORY}" "${VOL}/.samba4" "${SBIN}" "${LIBEXEC}" "${FAKEBIN}"

# Realistic boot.sh: the marker block must land before the native-manager
# echo, and nothing else may ever change.
{
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' 'set -eu'
    printf '%s\n' "echo 'boot: starting RAM disks'"
    printf '%s\n' "echo 'boot: starting native manager'"
    printf '%s\n' 'exec /mnt/Flash/service manager'
} > "${BOOT_SH}"

# Fake command injectables. Real `ps` is unavailable in many CI sandboxes.
{
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' 'case "${1:-}" in'
    printf '%s\n' '  -A)'
    printf '%s\n' '    case "$*" in'
    printf '%s\n' '      *args=*) mode=args ;;'
    printf '%s\n' '      *)       mode=comm ;;'
    printf '%s\n' '    esac'
    printf '%s\n' '    while IFS="|" read -r p c a; do'
    printf '%s\n' '      [ "${mode}" = "args" ] && printf "%s %s\n" "${p}" "${a}" || printf "%s %s\n" "${p}" "${c}"'
    printf '%s\n' '    done < "${FAKE_PROCS}"'
    printf '%s\n' '    ;;'
    printf '%s\n' '  -p)'
    printf '%s\n' '    target=${2:-}'
    printf '%s\n' '    case "$*" in'
    printf '%s\n' '      *args=*) mode=args ;;'
    printf '%s\n' '      *)       mode=comm ;;'
    printf '%s\n' '    esac'
    printf '%s\n' '    while IFS="|" read -r p c a; do'
    printf '%s\n' '      if [ "${p}" = "${target}" ]; then'
    printf '%s\n' '        [ "${mode}" = "args" ] && printf "%s\n" "${a}" || printf "%s\n" "${c}"'
    printf '%s\n' '      fi'
    printf '%s\n' '    done < "${FAKE_PROCS}"'
    printf '%s\n' '    ;;'
    printf '%s\n' 'esac'
    printf '%s\n' 'exit 0'
} > "${FAKEBIN}/fake_ps"

{
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' 'printf "%s\n" "$*" >> "${FAKE_KILL_LOG}"'
    printf '%s\n' 'case "${1:-}" in'
    printf '%s\n' '  -0)'
    printf '%s\n' '    target=${2:-}'
    printf '%s\n' '    while IFS="|" read -r p c a; do [ "${p}" = "${target}" ] && exit 0; done < "${FAKE_PROCS}"'
    printf '%s\n' '    exit 1'
    printf '%s\n' '    ;;'
    printf '%s\n' '  *)'
    printf '%s\n' '    target=$1'
    printf '%s\n' '    sed -e "/^${target}|/d" "${FAKE_PROCS}" > "${FAKE_PROCS}.new" || exit 1'
    printf '%s\n' '    mv "${FAKE_PROCS}.new" "${FAKE_PROCS}"'
    printf '%s\n' '    ;;'
    printf '%s\n' 'esac'
    printf '%s\n' 'exit 0'
} > "${FAKEBIN}/fake_kill"

{
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' "printf '%s\\n' 'tcp 0 0 *.139 *.* LISTEN'"
    printf '%s\n' "printf '%s\\n' 'tcp 0 0 *.445 *.* LISTEN'"
} > "${FAKEBIN}/fake_netstat"

printf '%s\n' '#!/bin/sh' 'exit 0' > "${FAKEBIN}/fake_acp"

# Fake smbd records a synthetic PID and a process entry instead of binding 445.
{
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' 'found=0'
    printf '%s\n' 'while IFS="|" read -r p c a; do [ "${p}" = "9001" ] && found=1; done < "${FAKE_PROCS}"'
    printf '%s\n' 'if [ "${found}" -eq 0 ]; then'
    printf '%s\n' '  printf "%s\n" "9001|smbd|$0 $*" >> "${FAKE_PROCS}"'
    printf '%s\n' 'fi'
    printf '%s\n' 'printf "%s\n" "9001" > "${FAKE_SMBD_PIDFILE}"'
    printf '%s\n' 'exit 0'
} > "${VOL}/.samba4/smbd"
chmod 0755 "${FAKEBIN}/fake_ps" "${FAKEBIN}/fake_kill" "${FAKEBIN}/fake_netstat" \
           "${FAKEBIN}/fake_acp" "${VOL}/.samba4/smbd"

FAKE_PROCS=${TEST_ROOT}/fake_procs
FAKE_KILL_LOG=${TEST_ROOT}/fake_kill.log
printf '%s\n' '1001|wcifsfs|/sbin/wcifsfs' > "${FAKE_PROCS}"
printf '%s\n' '1002|wcifsnd|/sbin/wcifsnd' >> "${FAKE_PROCS}"
printf '%s\n' '1003|ACPd|/sbin/ACPd' >> "${FAKE_PROCS}"
: > "${FAKE_KILL_LOG}"

export TC_ALLOW_REHEARSAL=1
export TC_ROOT_DIR="${MANAGED}"
export TC_BOOT_SH="${BOOT_SH}"
export TC_FLASH_DIR="${FLASH}"
export TC_RUNTIME_DIR="${MEMORY}/samba4"
export SBIN_DIR="${SBIN}"
export LIBEXEC_DIR="${LIBEXEC}"
export VOLUMES_BASE="${VOLUMES}"
export DATA_VOLUMES="${VOL} ${VOLUMES}/dk3"
export DATA_VOLUME_OVERRIDE="${VOL}"
export PS_BIN="${FAKEBIN}/fake_ps"
export NETSTAT_BIN="${FAKEBIN}/fake_netstat"
export ACP_BIN="${FAKEBIN}/fake_acp"
export TC_FAKE_KILL="${FAKEBIN}/fake_kill"
export FAKE_PROCS FAKE_KILL_LOG
export FAKE_SMBD_PIDFILE="${MEMORY}/samba4/var/smbd.pid"
export SHARE_NAME=share
export NETBIOS_NAME='TIME CAPSULE'
export MAX_PROCS=8

# Library under test (sourced directly for unit checks).
. "${PKG_ROOT}/deploy/smb3_common.sh"
nonweb_file "${BOOT_SH}" "${TEST_ROOT}/boot.nonweb.expected"

# --- 2. render_smb_conf ---------------------------------------------------
RENDERED_CHECK=${TEST_ROOT}/rendered.conf
check "render_smb_conf succeeds" \
    "render_smb_conf '${PKG_ROOT}/deploy/smb.conf.template' '${RENDERED_CHECK}' '${VOL}'"
check "rendered config has no unresolved placeholder" \
    "! file_has_text '${RENDERED_CHECK}' '{{'"
check "rendered config has no credential-looking field" \
    "! file_has_secret_field '${RENDERED_CHECK}'"
check "rendered config contains injected share path" \
    "file_has_text '${RENDERED_CHECK}' 'path = ${VOL}/share/smb3'"
check "rendered config keeps fruit:time machine" \
    "file_has_text '${RENDERED_CHECK}' 'fruit:time machine = yes'"

# --- 3. install_wcifsfs_guard must break the hard link --------------------
printf '%s\n' 'ORIGINAL MULTICALL BINARY' > "${TEST_ROOT}/orig_binary"
ln "${TEST_ROOT}/orig_binary" "${SBIN}/wcifsfs"
ln "${TEST_ROOT}/orig_binary" "${SBIN}/ACPd"
orig_inode=$(inode_of "${SBIN}/ACPd")

# QA regression: a pre-existing /usr/libexec/wcifsfs is a hard link of
# Apple's multi-call binary. It must ALSO receive a real no-op guard, while
# its siblings (ACPd, wcifsnd) keep both inode and bytes untouched.
printf '%s\n' 'APPLE MULTICALL BINARY v1' > "${TEST_ROOT}/orig_libexec"
ln "${TEST_ROOT}/orig_libexec" "${LIBEXEC}/wcifsfs"
ln "${TEST_ROOT}/orig_libexec" "${LIBEXEC}/ACPd"
ln "${TEST_ROOT}/orig_libexec" "${LIBEXEC}/wcifsnd"
libexec_orig_inode=$(inode_of "${LIBEXEC}/ACPd")

# Sentinel proving the root cause: guard_file_is_ours must not overwrite the
# caller's guard_target variable (POSIX sh has no reliable `local` here).
sentinel='/sbin/wcifsfs'
guard_target="${sentinel}"
guard_file_is_ours "${LIBEXEC}/wcifsfs" || true
check "guard_file_is_ours does not pollute caller variables" \
    "[ '${guard_target}' = '${sentinel}' ]"

check "install_wcifsfs_guard succeeds" "install_wcifsfs_guard"
check "wcifsfs is now the no-op guard" \
    "file_has_text '${SBIN}/wcifsfs' 'TC_SMB3 no-op guard'"
check "ACPd inode unchanged (no write-through)" \
    "[ '$(inode_of "${SBIN}/ACPd")' = '${orig_inode}' ]"
check "ACPd content unchanged (no write-through)" \
    "[ '$(sed -n '1p' "${SBIN}/ACPd")' = 'ORIGINAL MULTICALL BINARY' ]"
check "wcifsfs guard has a DIFFERENT inode than source" \
    "[ '$(inode_of "${SBIN}/wcifsfs")' != '${orig_inode}' ]"

dd if="${LIBEXEC}/wcifsfs" bs=1 count=64 of="${TEST_ROOT}/libexec.sig" 2>/dev/null
check "libexec guard signature is in first 64 bytes" \
    "file_has_text '${TEST_ROOT}/libexec.sig' 'TC_SMB3 no-op guard'"
check "libexec wcifsfs got exactly one no-op guard signature" \
    "[ '$(count_matching_lines "${LIBEXEC}/wcifsfs" 'TC_SMB3 no-op guard')' -eq 1 ]"
check "libexec guard has a DIFFERENT inode than source" \
    "[ '$(inode_of "${LIBEXEC}/wcifsfs")' != '${libexec_orig_inode}' ]"
check "libexec ACPd inode unchanged (no write-through)" \
    "[ '$(inode_of "${LIBEXEC}/ACPd")' = '${libexec_orig_inode}' ]"
check "libexec wcifsnd inode unchanged (no write-through)" \
    "[ '$(inode_of "${LIBEXEC}/wcifsnd")' = '${libexec_orig_inode}' ]"
check "libexec ACPd bytes unchanged" \
    "[ '$(sed -n '1p' "${LIBEXEC}/ACPd")' = 'APPLE MULTICALL BINARY v1' ]"
check "libexec wcifsnd bytes unchanged" \
    "[ '$(sed -n '1p' "${LIBEXEC}/wcifsnd")' = 'APPLE MULTICALL BINARY v1' ]"
check "install_wcifsfs_guard idempotent with libexec present" "install_wcifsfs_guard"
check "libexec guard still exactly one signature after rerun" \
    "[ '$(count_matching_lines "${LIBEXEC}/wcifsfs" 'TC_SMB3 no-op guard')' -eq 1 ]"

# --- 4. pkill_wcifsfs targets only wcifsfs --------------------------------
check "pkill_wcifsfs succeeds" "pkill_wcifsfs"
check "wcifsfs was signalled" "file_has_text '${FAKE_KILL_LOG}' '1001'"
check "wcifsnd was NOT signalled" "! file_has_text '${FAKE_KILL_LOG}' '1002'"
check "ACPd was NOT signalled" "! file_has_text '${FAKE_KILL_LOG}' '1003'"

# --- 5. install cycle #1 --------------------------------------------------
check "install_smb3.sh run #1" "'${PKG_ROOT}/deploy/install_smb3.sh' > '${TEST_ROOT}/install1.log' 2>&1"
check "TC_SMB3 marker count = 2 after install" "[ '$(marker_count "${BOOT_SH}")' -eq 2 ]"
check "TC_SMB3 block precedes native manager" "marker_before_manager '${BOOT_SH}'"
check "TC_SMB3 block is || true wrapped" "file_has_text '${BOOT_SH}' '} || true'"
check "TC_SMB3 marker launches hook in background" \
    "file_has_text '${BOOT_SH}' 'nohup /bin/sh' && file_has_text '${BOOT_SH}' '2>&1 &'"
check "TC_SMB3 marker redirects hook log to tmpfs" \
    "file_has_text '${BOOT_SH}' 'SM3_LOG=/mnt/Memory/tc_smb3_hook.log'"
check "TC_WEBSHARE marker count = 0 after install" "[ '$(web_marker_count "${BOOT_SH}")' -eq 0 ]"
nonweb_file "${BOOT_SH}" "${TEST_ROOT}/boot.nonweb.after1"
check "boot.sh non-marker lines byte-identical after install" \
    "text_files_equal '${TEST_ROOT}/boot.nonweb.expected' '${TEST_ROOT}/boot.nonweb.after1'"
cp "${BOOT_SH}" "${TEST_ROOT}/boot.after1"
check "installed boot hook is executable" "[ -x '${MANAGED}/bin/boot_hook.sh' ]"
check "boot hook recreates smbd compile-time paths" \
    "file_has_text '${MANAGED}/bin/boot_hook.sh' 'ncalrpc'"
check "boot hook has bounded dkN wait" \
    "file_has_text '${MANAGED}/bin/boot_hook.sh' 'MOUNT_RETRIES=1' && file_has_text '${MANAGED}/bin/boot_hook.sh' '-lt 30'"
HOOK_INSTALLED=${MANAGED}/bin/boot_hook.sh
HOOK_VOL_LINE=$(line_of "${HOOK_INSTALLED}" 'volume ready:')
HOOK_GUARD_LINE=$(line_of "${HOOK_INSTALLED}" 'install_wcifsfs_guard || sm3_log')
HOOK_SMbd_LINE=$(line_of "${HOOK_INSTALLED}" 'retry after re-killing wcifsfs')
check "boot hook installs wcifsfs guard AFTER volume ready" \
    "[ '${HOOK_VOL_LINE}' -gt 0 ] && [ '${HOOK_GUARD_LINE}' -gt '${HOOK_VOL_LINE}' ]"
check "boot hook starts smbd AFTER the guard" \
    "[ '${HOOK_SMbd_LINE}' -gt '${HOOK_GUARD_LINE}' ]"
check "boot hook verifies OUR smbd owns 445" \
    "file_has_text '${MANAGED}/bin/boot_hook.sh' 'FATAL 445 not owned by smbd'"
check "installed paths file has no unresolved placeholder" \
    "! file_has_text '${MANAGED}/bin/smb3_paths.sh' '{{'"
check "rendered config installed in runtime dir" "[ -f '${TC_RUNTIME_DIR}/smb.conf' ]"
check "installed config has no unresolved placeholder" \
    "! file_has_text '${TC_RUNTIME_DIR}/smb.conf' '{{'"
check "installed config has no credential-looking field" \
    "! file_has_secret_field '${TC_RUNTIME_DIR}/smb.conf'"
check "install wrote no credential-looking field into manifest" \
    "! file_has_secret_field '${MANAGED}/state/manifest'"

# --- 6. install cycle #2 (in-place update) --------------------------------
check "install_smb3.sh run #2 (update)" "'${PKG_ROOT}/deploy/install_smb3.sh' > '${TEST_ROOT}/install2.log' 2>&1"
check "TC_SMB3 marker count still 2 after update" "[ '$(marker_count "${BOOT_SH}")' -eq 2 ]"
check "boot.sh byte-identical after update" \
    "text_files_equal '${TEST_ROOT}/boot.after1' '${BOOT_SH}'"

# --- 6b. --refresh-marker replaces an OLD synchronous block ---------------
REFRESH_BOOT=${TEST_ROOT}/boot.needs_refresh
{
    printf '%s\n' '#!/bin/sh'
    printf '%s\n' 'set -eu'
    printf '%s\n' "echo 'boot: starting RAM disks'"
    printf '%s\n' '# >>> TC_SMB3 BEGIN >>>'
    printf '%s\n' '# tc-webshare-smb3: persistent SMB3 share; managed block, do not edit by hand.'
    printf '%s\n' '# Must stay BEFORE "boot: starting native manager" / the final exec.'
    printf '%s\n' '{'
    printf 'if [ -x %s ]; then\n' "${MANAGED}/bin/boot_hook.sh"
    printf '    %s >/dev/null 2>&1 || true\n' "${MANAGED}/bin/boot_hook.sh"
    printf '%s\n' 'fi'
    printf '%s\n' '} || true'
    printf '%s\n' '# <<< TC_SMB3 END <<<'
    printf '%s\n' "echo 'boot: starting native manager'"
    printf '%s\n' 'exec /mnt/Flash/service manager'
} > "${REFRESH_BOOT}"
nonweb_file "${REFRESH_BOOT}" "${TEST_ROOT}/refresh.nonweb.before"
check "install_smb3.sh --refresh-marker succeeds" \
    "TC_BOOT_SH='${REFRESH_BOOT}' '${PKG_ROOT}/deploy/install_smb3.sh' --refresh-marker > '${TEST_ROOT}/refresh.log' 2>&1"
check "refresh keeps exactly two TC_SMB3 markers" "[ '$(marker_count "${REFRESH_BOOT}")' -eq 2 ]"
check "refreshed block is asynchronous" "file_has_text '${REFRESH_BOOT}' 'nohup /bin/sh'"
check "refreshed block dropped the old synchronous call" \
    "! file_has_text '${REFRESH_BOOT}' '>/dev/null 2>&1 || true'"
nonweb_file "${REFRESH_BOOT}" "${TEST_ROOT}/refresh.nonweb.after"
check "refresh leaves non-marker lines byte-identical" \
    "text_files_equal '${TEST_ROOT}/refresh.nonweb.before' '${TEST_ROOT}/refresh.nonweb.after'"
check "refreshed block still precedes native manager" "marker_before_manager '${REFRESH_BOOT}'"
check "refresh did not remove the managed tree" "[ -d '${MANAGED}' ]"

# --- 7. Web-marker precondition -------------------------------------------
WEB_BOOT=${TEST_ROOT}/boot.with_web
{
    printf '%s\n' '# >>> TC_WEBSHARE BEGIN >>>'
    printf '%s\n' 'echo web'
    printf '%s\n' '# <<< TC_WEBSHARE END <<<'
    printf '%s\n' "echo 'boot: starting native manager'"
} > "${WEB_BOOT}"
cp "${WEB_BOOT}" "${WEB_BOOT}.before"
if TC_BOOT_SH="${WEB_BOOT}" "${PKG_ROOT}/deploy/install_smb3.sh" > "${TEST_ROOT}/web_refusal.log" 2>&1; then
    printf 'FAIL: install must refuse while TC_WEBSHARE markers exist\n'
    FAILURES=$((FAILURES + 1))
else
    printf 'PASS: install refuses while TC_WEBSHARE markers exist\n'
fi
check "refused install left web boot.sh untouched" \
    "text_files_equal '${WEB_BOOT}.before' '${WEB_BOOT}'"

# --- 8. uninstall cycle #1 ------------------------------------------------
check "uninstall_smb3.sh run #1" "'${PKG_ROOT}/deploy/uninstall_smb3.sh' > '${TEST_ROOT}/uninstall1.log' 2>&1"
check "TC_SMB3 marker count = 0 after uninstall" "[ '$(marker_count "${BOOT_SH}")' -eq 0 ]"
nonweb_file "${BOOT_SH}" "${TEST_ROOT}/boot.nonweb.after2"
check "boot.sh non-marker lines byte-identical after uninstall" \
    "text_files_equal '${TEST_ROOT}/boot.nonweb.expected' '${TEST_ROOT}/boot.nonweb.after2'"
check "managed tree removed" "[ ! -d '${MANAGED}' ]"
check "wcifsfs guard removed (native path restored)" \
    "! file_has_text '${SBIN}/wcifsfs' 'TC_SMB3 no-op guard'"
check "ACPd source still intact after full cycle" \
    "[ '$(sed -n '1p' "${SBIN}/ACPd")' = 'ORIGINAL MULTICALL BINARY' ]"
check "smbd worker stopped" "! file_has_text '${FAKE_PROCS}' '9001|smbd'"

# --- 9. uninstall cycle #2 (idempotent) -----------------------------------
check "uninstall_smb3.sh run #2 (already clean)" \
    "'${PKG_ROOT}/deploy/uninstall_smb3.sh' > '${TEST_ROOT}/uninstall2.log' 2>&1"

# --- 10. one more full cycle ----------------------------------------------
check "re-install after full rollback" \
    "'${PKG_ROOT}/deploy/install_smb3.sh' > '${TEST_ROOT}/install3.log' 2>&1"
check "marker = 2 on re-install" "[ '$(marker_count "${BOOT_SH}")' -eq 2 ]"
check "re-uninstall after rollback" \
    "'${PKG_ROOT}/deploy/uninstall_smb3.sh' > '${TEST_ROOT}/uninstall3.log' 2>&1"
check "marker = 0 on final uninstall" "[ '$(marker_count "${BOOT_SH}")' -eq 0 ]"
nonweb_file "${BOOT_SH}" "${TEST_ROOT}/boot.nonweb.final"
check "boot.sh non-marker lines byte-identical after all cycles" \
    "text_files_equal '${TEST_ROOT}/boot.nonweb.expected' '${TEST_ROOT}/boot.nonweb.final'"

# --- report ---------------------------------------------------------------
if [ "${FAILURES}" -eq 0 ]; then
    printf '\nSMB3 REHEARSAL: ALL PASS\n'
    rm -rf "${TEST_ROOT}"
    exit 0
fi
printf '\nSMB3 REHEARSAL: %s FAILURE(S)\n' "${FAILURES}"
printf 'scratch kept at: %s\n' "${TEST_ROOT}"
exit 1

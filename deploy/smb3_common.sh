#!/bin/sh
# ---------------------------------------------------------------------------
# smb3_common.sh - shared, dependency-light helpers for the SMB3 cutover.
#
# Target device: Apple AirPort Time Capsule J28/A1470, NetBSD 6.0 evbarm.
# The firmware userland has NO grep/wc/head/dirname/pgrep/mount/awk, so every
# helper below uses POSIX shell builtins plus sed/df/netstat/ps/ls/dd/mv.
# `sm3_kill`, `PS_BIN`, `NETSTAT_BIN` and `ACP_BIN` are injectable ONLY for
# host-side rehearsal (TC_ALLOW_REHEARSAL=1); their defaults are the real
# on-device commands.
#
# Callers source this file AFTER setting (optionally):
#   ROOT_DIR        managed tree                 (/mnt/Flash/.tc_smb3)
#   SBIN_DIR        directory holding wcifsfs    (/sbin)
#   LIBEXEC_DIR     secondary guard dir          (/usr/libexec)
#   DATA_VOLUMES    candidate dkN mounts
#   SHARE_NAME / NETBIOS_NAME / MAX_PROCS  smb.conf render parameters
#
# Copyright (C) 2026 tc-webshare contributors - GPL-3.0-or-later.
# ---------------------------------------------------------------------------

PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH

ROOT_DIR=${ROOT_DIR:-/mnt/Flash/.tc_smb3}

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Two INDEPENDENT markers. Web uninstall removes only TC_WEBSHARE; SMB3
# uninstall removes only TC_SMB3. MARK_* default to the SMB3 pair because
# this library belongs to the SMB3 package.
SMB3_MARK_BEGIN='# >>> TC_SMB3 BEGIN >>>'
SMB3_MARK_END='# <<< TC_SMB3 END <<<'
WEB_MARK_BEGIN='# >>> TC_WEBSHARE BEGIN >>>'
WEB_MARK_END='# <<< TC_WEBSHARE END <<<'
MARK_BEGIN=${MARK_BEGIN:-${SMB3_MARK_BEGIN}}
MARK_END=${MARK_END:-${SMB3_MARK_END}}

# Deliberately excludes grep/wc/head/awk/pgrep/mount. `mv` and `ps` are
# needed by the wcifsfs guard and the process-ownership checks.
REQUIRED_CMDS=${REQUIRED_CMDS:-mkdir cp rm chmod sleep ls df sed netstat cat dd mv}
require_cmds() {
    missing=''
    for cmd_name in ${REQUIRED_CMDS}; do
        command -v "${cmd_name}" >/dev/null 2>&1 || missing="${missing} ${cmd_name}"
    done
    [ -z "${missing}" ] || die "missing device commands:${missing}"
}

# Reject empty, relative, protected and too-shallow paths. /tmp paths are
# allowed only for host-side rehearsal, exactly as in deploy/common.sh.
guard_path() {
    guard_label=$1
    guard_target=$2
    case "${guard_target}" in
        '') die "${guard_label} is an empty path; refusing to continue" ;;
        /*) ;;
        *) die "${guard_label} must be an absolute path: ${guard_target}" ;;
    esac
    guard_norm=${guard_target%/}
    [ -n "${guard_norm}" ] || die "${guard_label} resolves to /"
    [ "${guard_norm}" != "/" ] || die "${guard_label} may not be /"
    if [ -n "${HOME:-}" ] && [ "${guard_norm}" = "${HOME}" ]; then
        die "${guard_label} may not be HOME (${HOME})"
    fi
    case "${guard_norm}" in
        /etc|/usr|/bin|/sbin|/var|/Library|/System|/dev|/proc|/Volumes|/tmp|/private/tmp)
            die "${guard_label} is a protected system path: ${guard_norm}" ;;
    esac
    case "${guard_norm}" in
        /Volumes/*|/mnt/Flash/*|/mnt/Memory/*) ;;
        /tmp/*)
            [ "${TC_ALLOW_REHEARSAL:-0}" = "1" ] || die "${guard_label} may not be under /tmp unless TC_ALLOW_REHEARSAL=1" ;;
        *) die "${guard_label} must be under /Volumes, /mnt/Flash or /mnt/Memory: ${guard_norm}" ;;
    esac
    guard_depth=0
    guard_rest=${guard_norm#/}
    while [ -n "${guard_rest}" ]; do
        guard_depth=$((guard_depth + 1))
        case "${guard_rest}" in
            */*) guard_rest=${guard_rest#*/} ;;
            *)   guard_rest='' ;;
        esac
    done
    [ "${guard_depth}" -ge 2 ] || die "${guard_label} is too shallow: ${guard_norm}"
    return 0
}

# Rehearsal override guard: real device values, or /tmp/... only when
# TC_ALLOW_REHEARSAL=1. This prevents a stray env var from redirecting the
# wcifsfs guard away from /sbin on a real device.
validate_override() {
    ov_label=$1
    ov_value=$2
    ov_real=$3
    case "${ov_value}" in
        "${ov_real}") return 0 ;;
        /tmp/*)
            [ "${TC_ALLOW_REHEARSAL:-0}" = "1" ] ||
                die "${ov_label} override requires TC_ALLOW_REHEARSAL=1: ${ov_value}"
            return 0 ;;
        *) die "${ov_label} must be ${ov_real} (or /tmp/... in rehearsal): ${ov_value}" ;;
    esac
}

# Second field of `df -k <path>` (available KiB), empty on failure.
df_avail_kb() {
    _df_line=$(df -k "$1" 2>/dev/null | sed -n '2p') || return 1
    set -- ${_df_line}
    [ "$#" -ge 4 ] || return 1
    case "$4" in
        ''|*[!0-9]*) return 1 ;;
        *) printf '%s\n' "$4" ;;
    esac
}

# First field of `df <path>` (filesystem device name).
df_fs() {
    _line=$(df "$1" 2>/dev/null | sed -n '2p') || return 1
    set -- ${_line}
    [ "$#" -ge 1 ] || return 1
    printf '%s\n' "$1"
}

# --- command injection points (rehearsal only) ----------------------------
ACP_BIN=${ACP_BIN:-/usr/bin/acp}
PS_BIN=${PS_BIN:-ps}
NETSTAT_BIN=${NETSTAT_BIN:-netstat}
DATA_VOLUMES=${DATA_VOLUMES:-'/Volumes/dk2 /Volumes/dk3'}
VOLUMES_BASE=${VOLUMES_BASE:-/Volumes}
MOUNT_RETRIES=${MOUNT_RETRIES:-15}
SBIN_DIR=${SBIN_DIR:-/sbin}
LIBEXEC_DIR=${LIBEXEC_DIR:-/usr/libexec}
SHARE_SUBDIR=${SHARE_SUBDIR:-share/smb3}
SHARE_NAME=${SHARE_NAME:-share}
NETBIOS_NAME=${NETBIOS_NAME:-'TIME CAPSULE'}
MAX_PROCS=${MAX_PROCS:-8}

# `kill` is a shell builtin on the device; keep using the builtin by default.
# Rehearsal injects a script that logs/removes FAKE_PROCS entries instead.
sm3_kill() {
    if [ "${TC_ALLOW_REHEARSAL:-0}" = "1" ] && [ -n "${TC_FAKE_KILL:-}" ]; then
        "${TC_FAKE_KILL}" "$@"
    else
        kill "$@"
    fi
}

# True when VOL is a mounted, writable filesystem (not the root of /Volumes).
# In rehearsal the fake volumes share the host filesystem, so the df-based
# distinction is intentionally relaxed.
data_volume_ready() {
    ready_vol=$1
    [ -d "${ready_vol}" ] || return 1
    [ -w "${ready_vol}" ] || return 1
    [ "${TC_ALLOW_REHEARSAL:-0}" = "1" ] && return 0
    base_fs=$(df_fs "${VOLUMES_BASE}" 2>/dev/null || true)
    vol_fs=$(df_fs "${ready_vol}" 2>/dev/null || true)
    [ -n "${base_fs}" ] && [ -n "${vol_fs}" ] && [ "${vol_fs}" != "${base_fs}" ]
}

# Actively mount (if needed) and print the usable data volume. The typed
# "path:s:<path>" argument is REQUIRED by diskd.useVolume; a bare path gets
# -6742 (device-verified). Never formats or partitions anything.
mount_data_volume() {
    if [ -n "${DATA_VOLUME_OVERRIDE:-}" ]; then
        if data_volume_ready "${DATA_VOLUME_OVERRIDE}"; then
            printf '%s\n' "${DATA_VOLUME_OVERRIDE}"
            return 0
        fi
        return 1
    fi
    for candidate in ${DATA_VOLUMES}; do
        if data_volume_ready "${candidate}"; then
            printf '%s\n' "${candidate}"
            return 0
        fi
        if [ -x "${ACP_BIN}" ]; then
            "${ACP_BIN}" rpc diskd.useVolume "path:s:${candidate}" >/dev/null 2>&1 || true
            retry=0
            while [ "${retry}" -lt "${MOUNT_RETRIES}" ]; do
                if data_volume_ready "${candidate}"; then
                    printf '%s\n' "${candidate}"
                    return 0
                fi
                retry=$((retry + 1))
                sleep 1
            done
        fi
    done
    return 1
}

# True when a TCP port appears in `netstat -an` as LISTEN. No grep/awk: the
# whole output is scanned line by line with shell builtins.
port_listening() {
    check_port=$1
    "${NETSTAT_BIN}" -an 2>/dev/null | ( found=1
        while IFS= read -r line; do
            case "${line}" in
                *LISTEN*)
                    case "${line} " in
                        *".${check_port} "*) found=0 ;;
                    esac
                    ;;
            esac
        done
        exit "${found}"
    )
}

# Copy boot.sh to OUT with the managed SMB3 marker block removed.
nonweb_file() {
    src_file=$1
    out_file=$2
    inside=0
    # One redirect for the whole loop: line-by-line ">>" fsyncs on Flash.
    {
        while IFS= read -r line || [ -n "${line}" ]; do
            case "${line}" in
                "${MARK_BEGIN}") inside=1; continue ;;
                "${MARK_END}")   inside=0; continue ;;
            esac
            [ "${inside}" -eq 1 ] || printf '%s\n' "${line}"
        done < "${src_file}"
    } > "${out_file}"
}

# Line-exact comparison of two TEXT files using only shell builtins.
text_files_equal() {
    left_file=$1
    right_file=$2
    exec 3< "${left_file}" 4< "${right_file}"
    cmp_result=0
    while :; do
        IFS= read -r left_line <&3; left_rc=$?
        IFS= read -r right_line <&4; right_rc=$?
        if [ "${left_rc}" -ne 0 ] && [ "${right_rc}" -ne 0 ]; then
            break
        fi
        if [ "${left_rc}" -ne 0 ] || [ "${right_rc}" -ne 0 ] ||
           [ "${left_line}" != "${right_line}" ]; then
            cmp_result=1
            break
        fi
    done
    exec 3<&- 4<&-
    return "${cmp_result}"
}

# Count managed marker lines (0, or exactly 2 when installed).
marker_count() {
    count=0
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            "${MARK_BEGIN}"|"${MARK_END}") count=$((count + 1)) ;;
        esac
    done < "$1"
    printf '%s\n' "${count}"
}

# Count the *Web* marker pair without touching the caller's MARK_* globals.
web_marker_count() {
    ( MARK_BEGIN="${WEB_MARK_BEGIN}"; MARK_END="${WEB_MARK_END}"; marker_count "$1" )
}

# Insert BLOCK before the native-manager echo/exec. boot.sh runs under
# `set -eu`; the block itself carries `|| true`.
insert_marker_block() {
    boot_file=$1
    block_file=$2
    out_file=$3
    inserted=0
    {
        while IFS= read -r line || [ -n "${line}" ]; do
            case "${line}" in
                *"starting native manager"*|*exec*"/mnt/Flash/service manager"*)
                    if [ "${inserted}" -eq 0 ]; then
                        while IFS= read -r block_line || [ -n "${block_line}" ]; do
                            printf '%s\n' "${block_line}"
                        done < "${block_file}"
                        inserted=1
                    fi
                    ;;
            esac
            printf '%s\n' "${line}"
        done < "${boot_file}"
        if [ "${inserted}" -eq 0 ]; then
            warn "no native-manager marker line in ${boot_file}; appending block"
            while IFS= read -r block_line || [ -n "${block_line}" ]; do
                printf '%s\n' "${block_line}"
            done < "${block_file}"
        fi
    } > "${out_file}"
    return 0
}

# --- SMB3-specific helpers ------------------------------------------------

# Kill ONLY wcifsfs. wcifsnd is a UDP discovery helper and is never touched.
# Enumerate with `ps -A -o pid= -o comm=`, then re-verify each candidate via
# `ps -p <pid> -o args=` before signalling. No pgrep, no blind pkill.
pkill_wcifsfs() {
    if ! "${PS_BIN}" -A -o pid= -o comm= >/dev/null 2>&1; then
        warn "ps unavailable; refusing to signal any process"
        return 1
    fi
    "${PS_BIN}" -A -o pid= -o comm= 2>/dev/null | ( failed=0
        while IFS= read -r wc_line; do
            set -- ${wc_line}
            [ "$#" -ge 2 ] || continue
            wc_pid=$1
            wc_comm=$2
            case "${wc_pid}" in
                ''|*[!0-9]*) continue ;;
            esac
            case "${wc_comm}" in
                wcifsfs|*/wcifsfs) ;;
                *) continue ;;
            esac
            wc_args=$("${PS_BIN}" -p "${wc_pid}" -o args= 2>/dev/null || true)
            case "${wc_args}" in
                *wcifsfs*)
                    if ! sm3_kill "${wc_pid}" 2>/dev/null; then
                        warn "could not signal wcifsfs PID ${wc_pid}"
                        failed=1
                    fi
                    ;;
                *) warn "PID ${wc_pid} failed ps -o args= ownership check; not killing" ;;
            esac
        done
        [ "${failed}" -eq 0 ]
    )
}

# True when TARGET is already our no-op guard. Read only the first 64 bytes
# with dd so a 10 MB multi-call binary cannot become a giant shell variable.
guard_file_is_ours() {
    # NOTE: POSIX sh has no `local` guarantee on every firmware shell, so use
    # deliberately unique names here. Assigning to the caller's `guard_target`
    # used to make the libexec branch copy the Apple binary onto itself
    # instead of copying our sbin guard (QA-found bug).
    gfo_target=$1
    [ -f "${gfo_target}" ] || return 1
    gfo_sig=$(dd if="${gfo_target}" bs=1 count=64 2>/dev/null || true)
    case "${gfo_sig}" in
        *"TC_SMB3 no-op guard"*) return 0 ;;
        *) return 1 ;;
    esac
}

# Write a no-op guard over /sbin/wcifsfs. CRITICAL: /sbin/wcifsfs,
# /sbin/wcifsnd and /sbin/ACPd are ~150 hard links to the SAME inode (19)
# of a multi-call binary. Writing directly to /sbin/wcifsfs would corrupt
# ACPd. We write a private temp file and `mv -f` it over the name: rename
# breaks the link instead of writing through to the shared inode.
install_wcifsfs_guard() {
    guard_sbin=${SBIN_DIR:-/sbin}
    [ -d "${guard_sbin}" ] || { warn "${guard_sbin} missing; wcifsfs guard skipped"; return 1; }
    guard_target="${guard_sbin}/wcifsfs"
    if guard_file_is_ours "${guard_target}"; then
        return 0
    fi
    guard_tmp="${guard_sbin}/.tc_smb3_wcifsfs.$$"
    rm -f "${guard_tmp}" 2>/dev/null || true
    {
        printf '%s\n' '#!/bin/sh'
        printf '%s\n' '# TC_SMB3 no-op guard: wcifsfs suppressed (445 belongs to smbd).'
        printf '%s\n' 'printf "%s\n" "tc_smb3: wcifsfs suppressed" >>/mnt/Memory/tc_smb3_guard.log 2>/dev/null || true'
        printf '%s\n' 'exit 0'
    } > "${guard_tmp}" || return 1
    chmod 0755 "${guard_tmp}" || { rm -f "${guard_tmp}"; return 1; }
    mv -f "${guard_tmp}" "${guard_target}" || { rm -f "${guard_tmp}"; return 1; }
    say "installed no-op wcifsfs guard at ${guard_target} (mv broke the hard link)"

    # Device-verified: /usr/libexec/wcifsfs does not exist today. If a future
    # firmware launches wcifsfs from there, guard that path too (idempotent,
    # also via mv). We do NOT create a new preserved hard link: rootfs resets
    # every boot, and the whole point is to keep wcifsfs suppressed.
    guard_libexec=${LIBEXEC_DIR:-/usr/libexec}
    if [ -f "${guard_libexec}/wcifsfs" ] && [ "${guard_libexec}/wcifsfs" != "${guard_target}" ]; then
        if ! guard_file_is_ours "${guard_libexec}/wcifsfs"; then
            guard_lex_tmp="${guard_libexec}/.tc_smb3_wcifsfs.$$"
            # Explicit source path: never rely on a helper having left the
            # caller's variables untouched (defence in depth for the fix above).
            cp "${guard_sbin}/wcifsfs" "${guard_lex_tmp}" 2>/dev/null || { warn "cannot stage ${guard_lex_tmp}"; return 0; }
            chmod 0755 "${guard_lex_tmp}" 2>/dev/null || true
            mv -f "${guard_lex_tmp}" "${guard_libexec}/wcifsfs" 2>/dev/null ||
                { rm -f "${guard_lex_tmp}"; warn "cannot guard ${guard_libexec}/wcifsfs"; }
        fi
    fi
    return 0
}

# True when PIDFILE holds a live PID whose ps args are our .samba4/smbd AND
# port 445 is LISTEN. Used for hook idempotency.
smbd_owns_445() {
    owner_pidfile=$1
    [ -f "${owner_pidfile}" ] || return 1
    owner_pid=$(cat "${owner_pidfile}" 2>/dev/null || true)
    case "${owner_pid}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    sm3_kill -0 "${owner_pid}" 2>/dev/null || return 1
    owner_args=$("${PS_BIN}" -p "${owner_pid}" -o args= 2>/dev/null || true)
    case "${owner_args}" in
        *smbd*) ;;
        *) return 1 ;;
    esac
    port_listening 445 || return 1
    return 0
}

# Render the parameterised template into tmpfs. Exactly four placeholders,
# all replaced with sed (| delimiter so absolute paths are safe). Reject
# unresolved placeholders and any password-looking line afterwards.
render_smb_conf() {
    tpl_file=$1
    out_file=$2
    vol_path=$3
    [ -f "${tpl_file}" ] || { warn "smb.conf template missing: ${tpl_file}"; return 1; }
    case "${vol_path}" in
        ''|*[!A-Za-z0-9_./-]*)
            warn "unsafe volume path for smb.conf: ${vol_path}"; return 1 ;;
    esac
    share_path="${vol_path}/${SHARE_SUBDIR}"
    case "${SHARE_NAME}" in
        ''|*'|'*|*'&'*|*'\'*) warn "unsafe SHARE_NAME"; return 1 ;;
    esac
    case "${NETBIOS_NAME}" in
        ''|*'|'*|*'&'*|*'\'*) warn "unsafe NETBIOS_NAME"; return 1 ;;
    esac
    case "${MAX_PROCS}" in
        ''|*[!0-9]*) warn "unsafe MAX_PROCS: ${MAX_PROCS}"; return 1 ;;
    esac
    sed -e "s|{{SHARE_PATH}}|${share_path}|g" \
        -e "s|{{SHARE_NAME}}|${SHARE_NAME}|g" \
        -e "s|{{NETBIOS_NAME}}|${NETBIOS_NAME}|g" \
        -e "s|{{MAX_PROCS}}|${MAX_PROCS}|g" \
        "${tpl_file}" > "${out_file}" || return 1
    while IFS= read -r rendered_line || [ -n "${rendered_line}" ]; do
        case "${rendered_line}" in
            *'{{'*)
                warn "unresolved placeholder in ${out_file}"; return 1 ;;
            *[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]*)
                warn "password-looking field in ${out_file}"; return 1 ;;
        esac
    done < "${out_file}"
    return 0
}

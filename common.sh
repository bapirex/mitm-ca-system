#!/system/bin/sh
# common.sh - shared paths, logging and trust-store helpers.
# Sourced by post-fs-data.sh, service.sh and uninstall.sh. POSIX sh only
# (BusyBox ash on device, dash/bash on the host test suite).
#
# Every path can be overridden through MITM_* environment variables so
# tests/run-host-tests.sh can exercise the real scripts inside a private
# mount namespace. On device the defaults below are always used.

MODDIR=${MODDIR:-${0%/*}}
# KernelSU runs module scripts with umask 0: without this, every file and
# directory created here (staging, state, log) would be world-writable.
umask 022
APEX_CACERTS=${MITM_APEX_CACERTS:-/apex/com.android.conscrypt/cacerts}
SYS_CACERTS=${MITM_SYS_CACERTS:-/system/etc/security/cacerts}
# Staging lives under /data/adb (root-only). v1.0.0/v1.1.0 staged under
# /data/local/tmp, which the adb shell user owns and could rename or
# replace; those legacy paths are still recognised so they can be cleaned.
WORK=${MITM_WORK:-/data/adb/mitm-ca-system}
WORK_APEX=$WORK/apex
WORK_SYS=$WORK/system
STATE=${MITM_STATE:-/data/adb/mitm-ca-system.state}
LEGACY_WORK=${MITM_LEGACY_WORK:-/data/local/tmp/mitm-ca-system}
LEGACY_STATE=${MITM_LEGACY_STATE:-/data/local/tmp/mitm-ca-system.state}
LOG=${MITM_LOG:-$MODDIR/mitm-ca-system.log}
LOG_MAX=${MITM_LOG_MAX:-65536}
CERTS=${MITM_CERTS:-$MODDIR/certs}
# KernelSU resumes boot after post-fs-data has blocked for 10 s. The APEX
# wait plus staging and verification must finish well inside that window,
# or zygote can start before the binds exist.
APEX_WAIT=${MITM_APEX_WAIT:-6}
RETRY_TRIES=${MITM_RETRY_TRIES:-6}
RETRY_SLEEP=${MITM_RETRY_SLEEP:-10}
ZYGOTE_PIDS=${MITM_ZYGOTE_PIDS-}

BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
[ -n "$BOOT_ID" ] || BOOT_ID=unknown

log() {
    echo "$(date '+%m-%d %H:%M:%S') mitm-ca-system: $*" >> "$LOG" 2>/dev/null
}

# Keep the log bounded: once it passes LOG_MAX bytes, keep the last 400 lines.
rotate_log() {
    [ -f "$LOG" ] || return 0
    _sz=$(wc -c < "$LOG" 2>/dev/null | tr -d ' ')
    [ -n "$_sz" ] && [ "$_sz" -gt "$LOG_MAX" ] || return 0
    tail -n 400 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG" 2>/dev/null
    rm -f "$LOG.tmp" 2>/dev/null
    return 0
}

# Resolve symlinks without requiring readlink -f.
resolve_path() {
    [ -d "$1" ] || return 1
    _r=$( (CDPATH= cd -- "$1" 2>/dev/null && pwd -P 2>/dev/null) ) && [ -n "$_r" ] || _r=$1
    printf '%s\n' "$_r"
}

count_files() {
    ls -A "$1" 2>/dev/null | wc -l | tr -d ' '
}

count_certs() {
    ls "$1" 2>/dev/null | grep -c '\.0$'
}

custom_count() {
    _n=0
    for _f in "$CERTS"/*.0; do
        [ -f "$_f" ] && _n=$((_n + 1))
    done
    printf '%s\n' "$_n"
}

apex_ready() {
    [ -d "$APEX_CACERTS" ] && [ "$(count_certs "$APEX_CACERTS")" -gt 0 ]
}

# "<major:minor> <root>" of the topmost mount at a mount point. For a bind
# mount the root is the source path relative to its backing filesystem,
# e.g. /adb/mitm-ca-system/apex, and "...//deleted" once the source has
# been removed. Exit status 1 means "nothing mounted here".
mount_src() {
    _mp=$(resolve_path "$1") || _mp=$1
    awk -v mp="$_mp" '
        {
            m = $5; r = $4
            gsub(/\\040/, " ", m)
            gsub(/\\040/, " ", r)
            if (m == mp) { dev = $3; root = r }
        }
        END { if (root != "") print dev " " root; else exit 1 }
    ' /proc/self/mountinfo 2>/dev/null
}

# Root field only (see mount_src).
mount_root() {
    _ms=$(mount_src "$1") || return 1
    printf '%s\n' "${_ms#* }"
}

# "<major:minor> <root>" that a bind mount of directory $1 would record:
# the backing mount's device, and the path relative to that mount, prefixed
# with the backing mount's own root (non-"/" when it is itself a bind).
fs_src() {
    _p=$(resolve_path "$1") || return 1
    awk -v p="$_p" '
        {
            mp = $5; r = $4
            gsub(/\\040/, " ", mp)
            gsub(/\\040/, " ", r)
            if (length(mp) >= len && substr(p, 1, length(mp)) == mp &&
                (length(p) == length(mp) || mp == "/" ||
                 substr(p, length(mp) + 1, 1) == "/")) {
                len = length(mp); best = mp; dev = $3; broot = r
            }
        }
        END {
            if (best == "") exit 1
            rel = (best == "/") ? p : substr(p, len + 1)
            if (broot == "/") broot = ""
            out = broot rel
            if (out == "") out = "/"
            print dev " " out
        }
    ' /proc/self/mountinfo 2>/dev/null
}

fs_root() {
    _fs=$(fs_src "$1") || return 1
    printf '%s\n' "${_fs#* }"
}

# "<major:minor> <root>" prefix that every mount sourced from staging dir
# $1 (or anything below it) carries. Works even when $1 was deleted: its
# parent still exists, so a stale ".../mitm-ca-system//deleted" is matched.
work_prefix() {  # $1 = staging dir
    _base=${1%/*}
    [ -n "$_base" ] || _base=/
    _bs=$(fs_src "$_base") || return 1
    _bdev=${_bs%% *}
    _br=${_bs#* }
    case "$_br" in
        /) printf '%s /%s\n' "$_bdev" "${1##*/}" ;;
        *) printf '%s %s/%s\n' "$_bdev" "$_br" "${1##*/}" ;;
    esac
}

mount_is_mitm() {  # true if the topmost mount at $1 is ours (current or legacy staging)
    _src=$(mount_src "$1") || return 1
    for _w in "$WORK" "$LEGACY_WORK"; do
        _pfx=$(work_prefix "$_w") || continue
        case "$_src" in
            "$_pfx"|"$_pfx"/*) return 0 ;;
        esac
    done
    return 1
}

# Remove our binds from both trust-store paths (never foreign mounts).
remove_mitm_binds() {
    for _mp in "$APEX_CACERTS" "$SYS_CACERTS"; do
        if mount_is_mitm "$_mp"; then
            if unmount_mitm "$_mp"; then
                log "removed our bind on $_mp"
            else
                log "WARN: cannot unmount our bind on $_mp"
            fi
        fi
    done
}

# Unmount every layer we own on a mount point. Never touches a foreign
# mount. Lazy unmount is the fallback when a file is still open.
unmount_mitm() {
    _n=0
    while mount_is_mitm "$1"; do
        [ "$_n" -lt 4 ] || return 1
        umount "$1" 2>/dev/null || umount -l "$1" 2>/dev/null || return 1
        _n=$((_n + 1))
    done
    return 0
}

# Staging left behind by v1.0.0/v1.1.0. Only call this once no legacy bind
# is mounted any more (deleting a live bind source empties the store).
remove_legacy_staging() {
    if [ -e "$LEGACY_WORK" ] || [ -e "$LEGACY_STATE" ]; then
        rm -rf "$LEGACY_WORK" "$LEGACY_STATE" "$LEGACY_STATE".* 2>/dev/null
        log "removed legacy staging under ${LEGACY_WORK%/*}"
    fi
}

# Verify what is actually visible through the mount point: the source must
# be OUR staging dir (same device and path, not a foreign or deleted one),
# the file count must match, and every byte must match. Sets VREASON.
verify_store() {  # $1 = staging dir, $2 = mount point
    _w=$1
    _mp=$2
    VREASON=""
    _src=$(mount_src "$_mp") || { VREASON="store is not bound"; return 1; }
    if [ "$_src" != "$(fs_src "$_w")" ]; then
        VREASON="mount source is ${_src#* }, expected $_w"
        return 1
    fi
    _want=$(count_files "$_w")
    _got=$(count_files "$_mp")
    [ "$_want" -gt 0 ] || { VREASON="staged store is empty"; return 1; }
    [ "$_got" -eq "$_want" ] || { VREASON="file count $_got != $_want"; return 1; }
    for _f in "$_w"/*; do
        [ -f "$_f" ] || continue
        cmp -s "$_f" "$_mp/${_f##*/}" || { VREASON="content mismatch: ${_f##*/}"; return 1; }
    done
    return 0
}

# Bind and verify; never leave a degraded store mounted.
bind_store() {  # $1 = staging dir, $2 = mount point
    _w=$1
    _mp=$2
    VREASON=""
    if ! mount --bind "$_w" "$_mp" 2>/dev/null; then
        VREASON="mount --bind failed"
        return 1
    fi
    verify_store "$_w" "$_mp" && return 0
    umount "$_mp" 2>/dev/null || umount -l "$_mp" 2>/dev/null || VREASON="$VREASON; unmount failed"
    return 1
}

# Build a complete merged store: every stock file from $1 plus every custom
# cert, then verify the staged count. Sets B_STOCK/B_ADD/B_SKIP/B_ERROR.
build_store() {  # $1 = stock dir, $2 = staging dir
    _src=$1
    _dst=$2
    B_STOCK=0
    B_ADD=0
    B_SKIP=0
    B_ERROR=""
    [ -d "$_src" ] || { B_ERROR="source missing: $_src"; return 1; }
    _src_files=$(count_files "$_src")
    [ "$_src_files" -gt 0 ] || { B_ERROR="source store is empty: $_src"; return 1; }
    rm -rf "$_dst" || { B_ERROR="cannot clear $_dst"; return 1; }
    mkdir -p "$_dst" || { B_ERROR="cannot create $_dst"; return 1; }
    for _c in "$_src"/*; do
        [ -f "$_c" ] || continue
        cp "$_c" "$_dst/" 2>/dev/null && B_STOCK=$((B_STOCK + 1))
    done
    if [ "$B_STOCK" -ne "$_src_files" ]; then
        B_ERROR="copied $B_STOCK of $_src_files stock files from $_src"
        rm -rf "$_dst"
        return 1
    fi
    for _f in "$CERTS"/*.0; do
        [ -f "$_f" ] || continue
        _b=${_f##*/}
        if [ -e "$_dst/$_b" ]; then
            cmp -s "$_f" "$_dst/$_b" && continue
            log "WARN: $_b differs from a stock cert with the same name in $_src; keeping stock"
            B_SKIP=$((B_SKIP + 1))
            continue
        fi
        if cp "$_f" "$_dst/$_b" 2>/dev/null; then
            B_ADD=$((B_ADD + 1))
        else
            B_ERROR="cannot stage $_b"
            rm -rf "$_dst"
            return 1
        fi
    done
    _staged=$(count_files "$_dst")
    if [ "$_staged" -ne $((B_STOCK + B_ADD)) ]; then
        B_ERROR="staged $_staged files, expected $((B_STOCK + B_ADD))"
        rm -rf "$_dst"
        return 1
    fi
    chmod 755 "$_dst" 2>/dev/null
    chmod 644 "$_dst"/* 2>/dev/null
    # Label the staged store system_file so every app domain can read it
    # through the bind (best-effort; a no-op without SELinux).
    chcon -R u:object_r:system_file:s0 "$_dst" 2>/dev/null || true
    return 0
}

# State file: v2 <boot_id> <ts> <a_stock> <a_add> <a_ok> <s_stock> <s_add> <s_ok>
# It certifies which staging dirs were built completely during THIS kernel
# boot. service.sh only reuses a staging dir when this matches.
write_state() {
    _tmp="$STATE.$$"
    if printf 'v2 %s %s %s %s %s %s %s %s\n' \
            "$BOOT_ID" "$(date +%s)" \
            "$A_STOCK" "$A_ADD" "$A_OK" "$S_STOCK" "$S_ADD" "$S_OK" > "$_tmp" 2>/dev/null \
            && mv "$_tmp" "$STATE" 2>/dev/null; then
        return 0
    fi
    rm -f "$_tmp" 2>/dev/null
    log "WARN: cannot write state file $STATE; service.sh will rebuild staging"
    return 1
}

read_state() {
    ST_VER=""
    ST_BOOT=""
    ST_TS=""
    ST_A_STOCK=0
    ST_A_ADD=0
    ST_A_OK=0
    ST_S_STOCK=0
    ST_S_ADD=0
    ST_S_OK=0
    [ -f "$STATE" ] || return 1
    read -r ST_VER ST_BOOT ST_TS ST_A_STOCK ST_A_ADD ST_A_OK \
        ST_S_STOCK ST_S_ADD ST_S_OK < "$STATE" 2>/dev/null || return 1
    [ "$ST_VER" = "v2" ] || return 1
    [ "$ST_BOOT" = "$BOOT_ID" ] || return 1
    case "$ST_A_STOCK$ST_A_ADD$ST_A_OK$ST_S_STOCK$ST_S_ADD$ST_S_OK" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# True if the apex staging dir is complete for the current boot. Sets
# A_*/S_*; S_OK=1 only if the system staging dir is complete as well, so a
# caller can rebuild just the system store instead of both.
state_matches_work() {
    read_state || return 1
    [ "$ST_A_OK" -eq 1 ] || return 1
    [ "$(count_files "$WORK_APEX")" -eq $((ST_A_STOCK + ST_A_ADD)) ] || return 1
    A_STOCK=$ST_A_STOCK
    A_ADD=$ST_A_ADD
    A_OK=1
    S_STOCK=0
    S_ADD=0
    S_OK=0
    if [ "$ST_S_OK" -eq 1 ] && \
            [ "$(count_files "$WORK_SYS")" -eq $((ST_S_STOCK + ST_S_ADD)) ]; then
        S_STOCK=$ST_S_STOCK
        S_ADD=$ST_S_ADD
        S_OK=1
    fi
    return 0
}

# Apps live in mount namespaces forked from zygote. A bind made or removed
# after zygote started may not propagate there, so after any change compare
# what zygote sees with what we see. Diagnostic only: logs, changes nothing.
check_zygote_view() {
    _pids=$ZYGOTE_PIDS
    [ -n "$_pids" ] || _pids=$(pidof zygote64 zygote 2>/dev/null)
    [ -n "$_pids" ] || { log "zygote not running; app view not checked"; return 0; }
    _rc=0
    _want_a=$(count_files "$APEX_CACERTS")
    _want_s=$(count_files "$SYS_CACERTS")
    for _pid in $_pids; do
        [ -d "/proc/$_pid/root" ] || continue
        _za=$(count_files "/proc/$_pid/root$APEX_CACERTS")
        _zs=$(count_files "/proc/$_pid/root$SYS_CACERTS")
        if [ "$_za" = "$_want_a" ] && [ "$_zs" = "$_want_s" ]; then
            log "zygote $_pid sees the same stores (apex $_za, system $_zs)"
        else
            log "WARN: zygote $_pid sees apex $_za / system $_zs, we see apex $_want_a / system $_want_s; apps keep the zygote view until the next reboot"
            _rc=1
        fi
    done
    return $_rc
}

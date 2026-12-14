#!/system/bin/sh
# common.sh - shared paths, logging and trust-store helpers.
# Sourced by post-fs-data.sh, service.sh and uninstall.sh. POSIX sh only
# (BusyBox ash on device, dash/bash on the host test suite).
#
# Every path can be overridden through MITM_* environment variables so
# tests/run-host-tests.sh can exercise the real scripts inside a private
# mount namespace. On device the defaults below are always used.

MODDIR=${MODDIR:-${0%/*}}
APEX_CACERTS=${MITM_APEX_CACERTS:-/apex/com.android.conscrypt/cacerts}
SYS_CACERTS=${MITM_SYS_CACERTS:-/system/etc/security/cacerts}
WORK=${MITM_WORK:-/data/local/tmp/mitm-ca-system}
WORK_APEX=$WORK/apex
WORK_SYS=$WORK/system
STATE=${MITM_STATE:-/data/local/tmp/mitm-ca-system.state}
LOG=${MITM_LOG:-$MODDIR/mitm-ca-system.log}
CERTS=${MITM_CERTS:-$MODDIR/certs}
APEX_WAIT=${MITM_APEX_WAIT:-20}
RETRY_TRIES=${MITM_RETRY_TRIES:-6}
RETRY_SLEEP=${MITM_RETRY_SLEEP:-10}

BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
[ -n "$BOOT_ID" ] || BOOT_ID=unknown

log() {
    echo "$(date '+%m-%d %H:%M:%S') mitm-ca-system: $*" >> "$LOG" 2>/dev/null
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

# Root field (field 4) of the topmost mount at a mount point. For a bind
# mount this is the source path relative to its backing filesystem, e.g.
# /local/tmp/mitm-ca-system/apex, and "...//deleted" once the source has
# been removed. Empty output means "nothing mounted here".
mount_root() {
    _mp=$(resolve_path "$1") || _mp=$1
    awk -v mp="$_mp" '
        {
            m = $5; r = $4
            gsub(/\\040/, " ", m)
            gsub(/\\040/, " ", r)
            if (m == mp) root = r
        }
        END { if (root != "") print root; else exit 1 }
    ' /proc/self/mountinfo 2>/dev/null
}

# Path of a directory relative to the mount that backs it. This is the
# value a bind mount records in mountinfo's root field.
fs_root() {
    _p=$(resolve_path "$1") || return 1
    awk -v p="$_p" '
        {
            mp = $5
            gsub(/\\040/, " ", mp)
            if (length(mp) > len && substr(p, 1, length(mp)) == mp &&
                (length(p) == length(mp) || substr(p, length(mp) + 1, 1) == "/")) {
                len = length(mp)
                best = mp
            }
        }
        END {
            if (len == 0) exit 1
            r = substr(p, len + 1)
            if (r == "") r = "/"
            print r
        }
    ' /proc/self/mountinfo 2>/dev/null
}

# Shared mountinfo-root prefix of every staging directory. Works even when
# $WORK itself was deleted: the parent still exists, so a stale mount from
# a previous run (root ".../mitm-ca-system/...//deleted") is recognised.
work_prefix() {
    _base=${WORK%/*}
    [ -n "$_base" ] || _base=/
    _br=$(fs_root "$_base") || return 1
    case "$_br" in
        /) printf '/%s\n' "${WORK##*/}" ;;
        *) printf '%s/%s\n' "$_br" "${WORK##*/}" ;;
    esac
}

is_our_mount() {  # $1 = mount point, $2 = expected staging dir
    _root=$(mount_root "$1") || return 1
    _want=$(fs_root "$2") || return 1
    [ "$_root" = "$_want" ]
}

mount_is_mitm() {  # true if the topmost mount at $1 is one of ours
    _root=$(mount_root "$1") || return 1
    _pfx=$(work_prefix) || return 1
    case "$_root" in
        "$_pfx"|"$_pfx"/*) return 0 ;;
    esac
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

# Verify what is actually visible through the mount point: the source must
# be OUR staging dir (not a foreign or deleted one), the file count must
# match, and every byte must match. Sets VREASON on failure.
verify_store() {  # $1 = staging dir, $2 = mount point
    _w=$1
    _mp=$2
    VREASON=""
    _root=$(mount_root "$_mp") || { VREASON="store is not bound"; return 1; }
    if [ "$_root" != "$(fs_root "$_w")" ]; then
        VREASON="mount source is $_root, expected $_w"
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
    chmod 644 "$_dst"/* 2>/dev/null
    # Platform TrustManager silently skips files without the system_file
    # context, so label everything we staged (best-effort).
    chcon -R u:object_r:system_file:s0 "$_dst" 2>/dev/null || true
    return 0
}

# State file: v2 <boot_id> <ts> <a_stock> <a_add> <a_ok> <s_stock> <s_add> <s_ok>
# It certifies that both staging dirs were built completely during THIS
# kernel boot. service.sh only reuses a staging dir when this matches.
write_state() {
    _tmp="$STATE.$$"
    printf 'v2 %s %s %s %s %s %s %s %s\n' \
        "$BOOT_ID" "$(date +%s)" \
        "$A_STOCK" "$A_ADD" "$A_OK" "$S_STOCK" "$S_ADD" "$S_OK" > "$_tmp" 2>/dev/null \
        && mv "$_tmp" "$STATE" 2>/dev/null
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
        *[!0-9]*) return 1 ;;
    esac
    return 0
}

# True only if both staged stores are complete for the current boot.
state_matches_work() {
    read_state || return 1
    [ "$ST_A_OK" -eq 1 ] && [ "$ST_S_OK" -eq 1 ] || return 1
    [ "$(count_files "$WORK_APEX")" -eq $((ST_A_STOCK + ST_A_ADD)) ] || return 1
    [ "$(count_files "$WORK_SYS")" -eq $((ST_S_STOCK + ST_S_ADD)) ] || return 1
    A_STOCK=$ST_A_STOCK
    A_ADD=$ST_A_ADD
    A_OK=1
    S_STOCK=$ST_S_STOCK
    S_ADD=$ST_S_ADD
    S_OK=1
    return 0
}

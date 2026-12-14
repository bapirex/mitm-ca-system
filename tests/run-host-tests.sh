#!/bin/sh
# tests/run-host-tests.sh - host-side regression suite for the module scripts.
#
# Exercises the REAL post-fs-data.sh / service.sh / uninstall.sh inside a
# private mount namespace against a fake trust store tree, including a
# faithful reproduction of the 2026-12-13 bench failure (bind left pointing
# at a deleted staging dir -> every app sees zero system roots).
#
#   tests/run-host-tests.sh
#
# Needs: unshare (util-linux), POSIX sh, busybox for the BusyBox pass.
# Exit status 0 = all scenarios passed. Nothing outside the temp dir is
# touched; every mount lives in the throwaway namespace.

set -u

if [ "${MITM_TEST_IN_NS:-0}" != "1" ]; then
    command -v unshare >/dev/null 2>&1 || { echo "unshare not found" >&2; exit 2; }
    exec unshare -rm --propagation private env MITM_TEST_IN_NS=1 \
        MITM_TEST_REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) \
        sh "$0" "$@"
fi

REPO=${MITM_TEST_REPO:?}
T=$(mktemp -d /tmp/mitm-host-tests.XXXXXX) || exit 1
LIVE=$T/live
APEX_STOCK=$T/apex-stock
SYS_STOCK=$T/sys-stock
CERTS=$T/certs
WORK=$T/work
STATE=$T/state
LOG=$T/module.log
APEX_LATE=$T/apex-late
FOREIGN=$T/foreign-empty
LEGACY=$T/legacy/mitm-ca-system

FAILED=0
PASSES=0

pass() { PASSES=$((PASSES + 1)); printf '  ok   %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$*"; }
check_eq() {  # actual expected what
    if [ "$1" = "$2" ]; then pass "$3 ($1)"; else fail "$3 (got $1, expected $2)"; fi
}

cleanup_mounts() {
    # unmount every layer stacked on the fake live paths
    i=0
    while [ "$i" -lt 10 ]; do
        mps=$(awk -v p="$LIVE/" 'index($5, p) == 1 { print $5 }' /proc/self/mountinfo | sort -r)
        [ -n "$mps" ] || return 0
        for mp in $mps; do
            umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null
        done
        i=$((i + 1))
    done
    echo "cleanup_mounts: mounts still stacked under $LIVE" >&2
    awk -v p="$LIVE/" 'index($5, p) == 1 { print $4" -> "$5 }' /proc/self/mountinfo >&2
    return 1
}

fsroot() {  # common.sh's own fs_root, for assertions
    ( MODDIR=$REPO MITM_LOG=/dev/null; . "$REPO/common.sh"; fs_root "$1" )
}

fixture() {
    cleanup_mounts || exit 1
    rm -rf "$T/work" "$STATE" "$STATE".* "$LOG" "$T/legacy"
    mkdir -p "$T/legacy"
    rm -rf "$APEX_LATE"; mkdir -p "$APEX_LATE"
    mkdir -p "$LIVE/apex" "$LIVE/system" "$CERTS"
    # base stock: what the OS normally has before the module binds anything
    mount --bind "$APEX_STOCK" "$LIVE/apex" || { echo "fixture: bind apex failed" >&2; exit 1; }
    mount --bind "$SYS_STOCK" "$LIVE/system" || { echo "fixture: bind system failed" >&2; exit 1; }
}

build_fixture() {
    rm -rf "$APEX_STOCK" "$SYS_STOCK" "$CERTS" "$FOREIGN"
    mkdir -p "$APEX_STOCK" "$SYS_STOCK" "$CERTS" "$FOREIGN"
    n=0
    while [ "$n" -lt 112 ]; do
        name=$(printf '%08x.0' $((0xa0000000 + n)))
        printf 'apex-stock-%s\n' "$n" > "$APEX_STOCK/$name"
        printf 'apex-stock-%s\n' "$n" > "$SYS_STOCK/$name"   # shared stock certs
        n=$((n + 1))
    done
    n=0
    while [ "$n" -lt 37 ]; do
        name=$(printf '%08x.0' $((0xc0000000 + n)))
        printf 'system-only-%s\n' "$n" > "$SYS_STOCK/$name"
        n=$((n + 1))
    done
    n=0
    while [ "$n" -lt 8 ]; do
        name=$(printf '%08x.0' $((0xd0000000 + n)))
        printf 'apex-only-%s\n' "$n" > "$APEX_STOCK/$name"
        n=$((n + 1))
    done
    printf 'custom-proxyman\n' > "$CERTS/243f0bfb.0"
    printf 'custom-burp\n' > "$CERTS/c8750f0d.0"
}

run_script() {  # $1 = script, rest = env overrides as KEY=VAL
    _script=$1
    shift
    env MITM_APEX_CACERTS=$LIVE/apex MITM_SYS_CACERTS=$LIVE/system \
        MITM_WORK=$WORK MITM_STATE=$STATE MITM_LOG=$LOG MITM_CERTS=$CERTS \
        MITM_LEGACY_WORK=$LEGACY MITM_LEGACY_STATE=$LEGACY.state \
        MITM_APEX_WAIT=0 MITM_RETRY_TRIES=1 MITM_RETRY_SLEEP=0 "$@" \
        ${MITM_TEST_SH:-sh} "$REPO/$_script"
}

count() { ls -A "$1" 2>/dev/null | wc -l | tr -d ' '; }
root_of() { awk -v mp="$1" '$5==mp{r=$4} END{if(r=="")exit 1; print r}' /proc/self/mountinfo; }

module_list() {  # ls of every mitm bind root currently present
    awk -v w="$WORK" '$4 ~ w {print $4" -> "$5}' /proc/self/mountinfo
}

scenario_happy_path() {
    echo "scenario: happy path (both stores complete and verified)"
    fixture
    run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 122 "apex store = 120 stock + 2 custom"
    check_eq "$(count "$LIVE/system")" 151 "system store = 149 stock + 2 custom"
    check_eq "$(root_of "$LIVE/apex")" "$(fsroot "$WORK/apex")" "apex bind source is our staging dir"
    check_eq "$(root_of "$LIVE/system")" "$(fsroot "$WORK/system")" "system bind source is our staging dir"
    cmp -s "$CERTS/243f0bfb.0" "$LIVE/apex/243f0bfb.0" && pass "custom cert visible in apex store" || fail "custom cert missing from apex store"
    cmp -s "$CERTS/c8750f0d.0" "$LIVE/system/c8750f0d.0" && pass "custom cert visible in system store" || fail "custom cert missing from system store"
    check_eq "$(ls "$LIVE/system" | grep -c '^c0')" 37 "37 system-only stock certs preserved (were lost by v1.0.0)"
    check_eq "$(ls -A "$LIVE/apex" | grep -c '^d0')" 8 "8 apex-only stock certs preserved"
    grep -q 'apex store bound and verified' "$LOG" && pass "apex bind logged as verified" || fail "no verified apex bind log line"
    grep -q 'FATAL' "$LOG" && fail "unexpected FATAL in log" || pass "no FATAL in log"
}

scenario_rerun_same_boot() {
    echo "scenario: post-fs-data re-run in the same boot (soft reboot) replaces its own bind"
    run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 122 "apex store still complete after re-run"
    check_eq "$(count "$LIVE/system")" 151 "system store still complete after re-run"
    grep -q 'removed stale bind' "$LOG" && pass "re-run removed its own stale bind first" || fail "stale bind not detected on re-run"
    grep -q 'FAILED' "$LOG" && fail "bind failure logged" || pass "no bind failure logged"
}

scenario_zero_certs() {
    echo "scenario: all staged certs removed while a bind is live"
    fixture
    run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 122 "module bind live before removal"
    mkdir -p "$T/empty-certs"
    run_script post-fs-data.sh MITM_CERTS="$T/empty-certs"
    check_eq "$(count "$LIVE/apex")" 120 "post-fs-data restored the stock apex store"
    check_eq "$(count "$LIVE/system")" 149 "post-fs-data restored the stock system store"
    grep -q "$WORK" /proc/self/mountinfo && fail "module bind survived cert removal" || pass "no module bind after cert removal"
    [ -e "$WORK" ] && fail "staging dir survived cert removal" || pass "staging dir removed with no certs"
    run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 122 "staging recovers when certs return"
    run_script service.sh MITM_CERTS="$T/empty-certs"
    check_eq "$(count "$LIVE/apex")" 120 "service.sh also restores stock when certs disappear"
    check_eq "$(count "$LIVE/system")" 149 "service.sh restores stock system store"
    grep -q "$WORK" /proc/self/mountinfo && fail "service.sh left a module bind" || pass "service.sh left no module bind"
    run_script post-fs-data.sh
}

scenario_original_bug_repro() {
    echo "scenario: 2026-12-13 reproduction (bind source deleted -> empty store)"
    fixture
    # recreate the state observed on the bench: module bind in place, staging
    # deleted underneath it, both stores showing zero certs.
    rm -rf "$WORK"
    mkdir -p "$WORK/apex" "$WORK/system"
    cp "$APEX_STOCK"/* "$WORK/apex/"
    cp  "$SYS_STOCK"/* "$WORK/system/"
    mount --bind "$WORK/apex" "$LIVE/apex"
    mount --bind "$WORK/system" "$LIVE/system"
    rm -rf "$WORK"
    check_eq "$(count "$LIVE/apex")" 0 "empty apex store reproduced"
    check_eq "$(count "$LIVE/system")" 0 "empty system store reproduced"
    root_of "$LIVE/apex" | grep -q '//deleted$' && pass "mountinfo shows deleted staging source ($(root_of "$LIVE/apex"))" || fail "deleted source not reflected in mountinfo"
    # the v1.0.0 liveness check: grep " $mp " /proc/mounts -> false positive
    if grep -q " $LIVE/apex " /proc/mounts 2>/dev/null; then
        pass "legacy 'bound()' check false-positives on the empty mount (confirmed root cause #2)"
    else
        fail "legacy bound() did not false-positive"
    fi
    printf 'v2 deadbeef 1 120 2 1 149 2 1\n' > "$STATE"   # stale state from that boot
    run_script service.sh
    check_eq "$(count "$LIVE/apex")" 122 "service.sh restored a complete apex store"
    check_eq "$(count "$LIVE/system")" 151 "service.sh restored a complete system store"
    check_eq "$(root_of "$LIVE/apex")" "$(fsroot "$WORK/apex")" "restored apex bind points at live staging dir"
    grep -q 'stale for boot\|unhealthy' "$LOG" && pass "degraded store detected and repaired" || fail "degraded store not detected"
    grep -q 'FATAL' "$LOG" && fail "service.sh logged FATAL" || pass "service.sh finished cleanly"
}

scenario_late_apex() {
    echo "scenario: APEX store empty at post-fs-data (the 19:59 race)"
    fixture
    # the apex store exists but is still empty when post-fs-data runs
    mount --bind "$APEX_LATE" "$LIVE/apex"
    run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 0 "empty apex store left as the stock view"
    check_eq "$(count "$LIVE/system")" 149 "stock system store left untouched (no degraded bind)"
    grep -q 'leaving both stock stores untouched' "$LOG" && pass "empty apex handled by bailing out" || fail "no bail-out log line"
    # apex activates a moment later; service.sh must build and bind then
    cp "$APEX_STOCK"/* "$APEX_LATE"/
    run_script service.sh
    check_eq "$(count "$LIVE/apex")" 122 "service.sh built and bound the apex store late"
    check_eq "$(count "$LIVE/system")" 151 "service.sh built and bound the system store late"
    grep -q 'rebuilt staging' "$LOG" && pass "late build logged" || fail "late build not logged"
}

scenario_partial_staging() {
    echo "scenario: staging dir truncated between post-fs-data and service.sh"
    fixture
    run_script post-fs-data.sh
    rm -f "$WORK/apex/"*
    check_eq "$(count "$LIVE/apex")" 0 "truncating the live source empties the bound view"
    run_script service.sh
    check_eq "$(count "$LIVE/apex")" 122 "service.sh rebuilt the truncated apex store"
    check_eq "$(count "$LIVE/system")" 151 "system store still complete"
    check_eq "$(root_of "$LIVE/apex")" "$(fsroot "$WORK/apex")" "apex bind source is the rebuilt dir"
}

scenario_state_previous_boot() {
    echo "scenario: state file belongs to a previous kernel boot"
    fixture
    run_script post-fs-data.sh
    printf 'v2 00000000-0000-0000-0000-000000000000 1 120 2 1 149 2 1\n' > "$STATE"
    : > "$LOG"
    run_script service.sh
    grep -q 'missing or stale for boot' "$LOG" && pass "stale state detected by boot id" || fail "stale state not detected"
    check_eq "$(count "$LIVE/apex")" 122 "apex store correct after stale-state rebuild"
    check_eq "$(count "$LIVE/system")" 151 "system store correct after stale-state rebuild"
}

scenario_foreign_and_collision() {
    echo "scenario: foreign mount on a store path, then collision handling"
    fixture
    printf 'custom-proxyman-CHANGED\n' > "$CERTS/243f0bfb.0"
    stockname=$(ls "$APEX_STOCK" | head -n 1)
    printf 'impostor-with-a-stock-name\n' > "$CERTS/$stockname"
    mount --bind "$FOREIGN" "$LIVE/apex"
    run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 0 "foreign empty mount left in place (not ours to unmount)"
    grep -q 'foreign mount' "$LOG" && pass "foreign mount detected and warned" || fail "foreign mount not warned"
    grep -q 'apex store still empty' "$LOG" && pass "no partial store bound over the foreign mount" || fail "partial store was bound"
    grep -q "$WORK/system" /proc/self/mountinfo && fail "system store bound while apex was unusable" || pass "no system bind while apex was unusable"
    umount "$LIVE/apex"
    run_script service.sh
    check_eq "$(count "$LIVE/apex")" 122 "service.sh bound a complete apex store after the foreign mount went away"
    check_eq "$(ls "$LIVE/apex" | grep -c '^a0')" 112 "all shared stock certs present"
    cmp -s "$APEX_STOCK/$stockname" "$LIVE/apex/$stockname" && pass "impostor cert kept the stock content" || fail "stock cert overwritten by impostor"
    check_eq "$(count "$LIVE/system")" 151 "system store complete"
    grep -q 'differs from a stock cert' "$LOG" && pass "collision skipped with a warning" || fail "collision not warned"
    check_eq "$(count "$LIVE/apex")" 122 "collision did not grow the store"
    check_eq "$(count "$LIVE/system")" 151 "collision did not grow the system store"
}

scenario_uninstall() {
    echo "scenario: uninstall while a degraded bind is mounted"
    fixture
    mkdir -p "$WORK"
    mount --bind "$WORK" "$LIVE/apex"
    rm -rf "$WORK"
    check_eq "$(count "$LIVE/apex")" 0 "degraded bind in place before uninstall"
    run_script uninstall.sh
    check_eq "$(count "$LIVE/apex")" 120 "uninstall restored the stock apex store"
    check_eq "$(count "$LIVE/system")" 149 "uninstall left the stock system store"
    root_of "$LIVE/apex" | grep -q '//deleted$' && fail "deleted bind still present after uninstall" || pass "no stale bind after uninstall"
    [ -e "$WORK" ] && fail "staging dir still present after uninstall" || pass "staging dir removed"
    [ -e "$STATE" ] && fail "state file still present after uninstall" || pass "state file removed"
}

scenario_legacy_bind() {
    echo "scenario: upgrade from v1.1.0 in the same kernel boot (legacy /data/local/tmp bind)"
    fixture
    mkdir -p "$LEGACY/apex" "$LEGACY/system"
    cp "$APEX_STOCK"/* "$LEGACY/apex/"
    cp "$SYS_STOCK"/* "$LEGACY/system/"
    printf 'v2 x\n' > "$LEGACY.state"
    mount --bind "$LEGACY/apex" "$LIVE/apex"
    mount --bind "$LEGACY/system" "$LIVE/system"
    run_script post-fs-data.sh
    check_eq "$(root_of "$LIVE/apex")" "$(fsroot "$WORK/apex")" "legacy apex bind replaced by the new staging"
    check_eq "$(awk -v l="$LEGACY" 'index($4, l) || index($4, "/legacy/") {n++} END {print n+0}' /proc/self/mountinfo)" 0 "no legacy bind left"
    check_eq "$(count "$LIVE/apex")" 122 "apex store complete after upgrade"
    check_eq "$(count "$LIVE/system")" 151 "system store complete after upgrade"
    [ -e "$LEGACY" ] || [ -e "$LEGACY.state" ] && fail "legacy staging left behind" || pass "legacy staging removed"
    grep -q 'removed stale bind' "$LOG" && pass "legacy bind recognised as ours" || fail "legacy bind treated as foreign"
}

scenario_system_only_rebuild() {
    echo "scenario: only the system store failed; service.sh must not touch the apex bind"
    fixture
    run_script post-fs-data.sh
    apex_before=$(root_of "$LIVE/apex")
    umount "$LIVE/system"
    rm -rf "$WORK/system"
    read -r v b ts as aa ao ss sa so < "$STATE"
    printf '%s %s %s %s %s %s 0 0 0\n' "$v" "$b" "$ts" "$as" "$aa" "$ao" > "$STATE"
    : > "$LOG"
    run_script service.sh
    grep -q 'rebuilding the system store only' "$LOG" && pass "system-only rebuild chosen" || fail "system-only rebuild not chosen"
    grep -q 'rebuilding from stock' "$LOG" && fail "full rebuild churned the apex store" || pass "no full rebuild"
    grep -q 'apex store unhealthy\|removed our bind on' "$LOG" && fail "apex bind was disturbed" || pass "apex bind left alone"
    check_eq "$(root_of "$LIVE/apex")" "$apex_before" "apex bind unchanged"
    check_eq "$(count "$LIVE/system")" 151 "system store rebuilt and bound"
    grep -q 'all stores healthy' "$LOG" && pass "service.sh reports healthy" || fail "service.sh did not finish healthy"
}

scenario_zygote_view() {
    echo "scenario: service.sh compares its result with zygote's mount namespace"
    fixture
    run_script post-fs-data.sh
    # a process in its own mount namespace that never got our apex bind
    rm -f "$T/ns-ready"
    unshare -m --propagation private sh -c "umount -l '$LIVE/apex'; touch '$T/ns-ready'; exec sleep 30" &
    nspid=$!
    n=0
    while [ ! -e "$T/ns-ready" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    rm -f "$WORK/apex/"*   # force a repair so service.sh changes a bind
    : > "$LOG"
    run_script service.sh MITM_ZYGOTE_PIDS="$nspid"
    check_eq "$(count "$LIVE/apex")" 122 "apex store repaired in our namespace"
    grep -q "WARN: zygote $nspid sees apex 120" "$LOG" && pass "stale app-side view reported" || fail "zygote mismatch not reported"
    kill "$nspid" 2>/dev/null; wait "$nspid" 2>/dev/null
    rm -f "$WORK/apex/"*
    : > "$LOG"
    run_script service.sh MITM_ZYGOTE_PIDS="$$"
    grep -q "zygote $$ sees the same stores" "$LOG" && pass "matching zygote view logged" || fail "matching zygote view not logged"
}

scenario_log_rotation() {
    echo "scenario: log stays bounded"
    fixture
    n=0
    while [ "$n" -lt 2000 ]; do echo "filler line $n ........................................"; n=$((n + 1)); done > "$LOG"
    run_script post-fs-data.sh MITM_LOG_MAX=4096
    lines=$(wc -l < "$LOG" | tr -d ' ')
    [ "$lines" -le 420 ] && pass "log trimmed ($lines lines)" || fail "log not trimmed ($lines lines)"
    grep -q 'apex store bound and verified' "$LOG" && pass "new entries kept after trim" || fail "entries lost"
}

scenario_umask_zero() {
    echo "scenario: KernelSU runs scripts with umask 0 (nothing may become world-writable)"
    fixture
    rm -f "$LOG"
    ( umask 000; run_script post-fs-data.sh )
    perms() { stat -c '%a' "$1" 2>/dev/null; }
    check_eq "$(perms "$WORK")" 700 "staging root is root-only"
    check_eq "$(perms "$WORK/apex")" 755 "bound apex dir not world-writable"
    check_eq "$(perms "$WORK/system")" 755 "bound system dir not world-writable"
    check_eq "$(perms "$STATE")" 644 "state file not world-writable"
    check_eq "$(perms "$LOG")" 644 "log not world-writable"
    check_eq "$(find "$WORK" -perm -o+w | wc -l | tr -d ' ')" 0 "no world-writable entry in staging"
}

scenario_busybox() {
    echo "scenario: busybox ash (closest host analogue of Android sh)"
    command -v busybox >/dev/null 2>&1 || { echo "  skip (busybox not installed)"; return 0; }
    fixture
    MITM_TEST_SH="busybox sh" run_script post-fs-data.sh
    check_eq "$(count "$LIVE/apex")" 122 "busybox: apex store complete"
    check_eq "$(count "$LIVE/system")" 151 "busybox: system store complete"
    run_script service.sh
    check_eq "$(count "$LIVE/apex")" 122 "busybox: service.sh verifies without rebuilding"
    grep -q 'store verified' "$LOG" && pass "busybox: health check passed" || fail "busybox: health check did not pass"
}

build_fixture
echo "repo: $REPO"
echo "fixture: $T"
scenario_happy_path
scenario_rerun_same_boot
scenario_zero_certs
scenario_original_bug_repro
scenario_late_apex
scenario_partial_staging
scenario_state_previous_boot
scenario_foreign_and_collision
scenario_uninstall
scenario_legacy_bind
scenario_system_only_rebuild
scenario_zygote_view
scenario_log_rotation
scenario_umask_zero
scenario_busybox

cleanup_mounts
rm -rf "$T"
echo
echo "hash-cert.sh (OpenSSL cross-check):"
if sh "$REPO/tests/hash-cert-tests.sh"; then
    :
else
    FAILED=$((FAILED + 1))
fi
echo
echo "action.sh / customize.sh (on-device staging):"
if sh "$REPO/tests/action-tests.sh"; then
    :
else
    FAILED=$((FAILED + 1))
fi
echo
echo "packaging (make-zip.sh):"
if sh "$REPO/tests/package-tests.sh"; then
    :
else
    FAILED=$((FAILED + 1))
fi
echo
if [ "$FAILED" -eq 0 ]; then
    echo "PASS: $PASSES store checks + hash-cert + action + packaging checks, 0 failed"
    exit 0
fi
echo "FAIL: $FAILED check group(s) failed, $PASSES store checks passed"
exit 1

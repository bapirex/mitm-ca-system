#!/system/bin/sh
# hash-cert.sh [--pem-out FILE] <certfile>
# Prints "<subject_hash_old>.0" for the certificate. With --pem-out, also
# writes the normalized PEM encoding there (handy for trust-store staging).
# Only needs: sh, awk, base64, cmp, cut, grep, md5sum, mktemp, tr, xxd
# (toybox or BusyBox provide all of them).
# POSIX-sh clean on purpose (dash, BusyBox ash, mksh, bash), no bashisms.
#
# Algorithm (matches `openssl x509 -subject_hash_old`):
#   name = hex( MD5(subject_DER)[3] MD5[2] MD5[1] MD5[0] ) + ".0"
# where subject_DER is the exact DER bytes (tag+length+value) of the
# subject Name, the 6th child of tbsCertificate
# ([0] version?, serial, sig-alg, issuer, validity, subject, ...).

umask 022   # KernelSU runs module scripts with umask 0

HEX=""
LEN=0
HDR=0
TAG=""

# hex_substr <offset> <length> - POSIX-safe substring of $HEX (chars, not bytes).
# cut is used instead of expr substr: toybox expr on Android does not
# implement substr.
hex_substr() {
    printf '%s' "$HEX" | cut -c$(( $1 + 1 ))-$(( $1 + $2 )) 2>/dev/null
}

byte_at() {
    # $1 = byte offset -> prints two hex chars
    printf '%s' "$(hex_substr $(( $1 * 2 )) 2)"
}

# read_tlv <byte-offset>
# sets TAG (decimal), LEN (decimal), HDR (header bytes), NEXT (offset after)
read_tlv() {
    _o=$1
    _b=$((0x$(byte_at "$_o")))
    TAG=$_b
    _o=$((_o + 1))
    _l=$((0x$(byte_at "$_o")))
    _o=$((_o + 1))
    if [ "$_l" -lt 128 ]; then
        LEN=$_l
        HDR=2
        NEXT=$((_o + LEN))
    else
        _n=$((_l - 128))
        if [ "$_n" -eq 0 ] || [ "$_n" -gt 4 ]; then
            echo "hash-cert: unsupported length encoding" >&2
            return 1
        fi
        LEN=$((0x$(hex_substr $((_o * 2)) $((_n * 2)))))
        HDR=$((2 + _n))
        NEXT=$((_o + LEN))
    fi
    return 0
}

# child walker is inlined in main() below

main() {
    PEM_OUT=""
    if [ "$1" = "--pem-out" ]; then
        [ -n "$2" ] || { echo "usage: hash-cert.sh [--pem-out FILE] <cert-file>" >&2; return 2; }
        PEM_OUT=$2
        shift 2
    fi
    [ -n "$1" ] || { echo "usage: hash-cert.sh [--pem-out FILE] <cert-file>" >&2; return 2; }
    [ -f "$1" ] || { echo "hash-cert: not found: $1" >&2; return 2; }
    # Private temp dir (mode 0700): Android has no /tmp, so fall back to
    # /data/local/tmp; nothing predictable is created in a shared directory.
    _tmp=""
    for _d in "${TMPDIR:-}" /tmp /data/local/tmp; do
        [ -n "$_d" ] && [ -d "$_d" ] && [ -w "$_d" ] || continue
        _tmp=$(mktemp -d "$_d/hashcert.XXXXXX" 2>/dev/null) && break
        _tmp=""
    done
    [ -n "$_tmp" ] || { echo "hash-cert: no writable temp directory" >&2; return 2; }
    _der="$_tmp/cert.der"
    _subj="$_tmp/subject.der"
    # shellcheck disable=SC2064
    trap "rm -rf '$_tmp'" EXIT INT TERM

    if grep -q -- '-----BEGIN CERTIFICATE-----' "$1" 2>/dev/null; then
        # PEM armor (first cert if several): strip headers, base64-decode
        awk '/-----BEGIN CERTIFICATE-----/{f=1;next}/-----END CERTIFICATE-----/{f=0}f' "$1" \
            | base64 -d > "$_der" 2>/dev/null
    else
        # assume raw DER
        cp "$1" "$_der"
    fi
    [ -s "$_der" ] || { echo "hash-cert: could not decode: $1" >&2; return 1; }

    HEX=$(xxd -p "$_der" | tr -d '\n')
    [ -n "$HEX" ] || { echo "hash-cert: xxd failed" >&2; return 1; }

    # outer Certificate SEQUENCE
    read_tlv 0 || return 1
    [ "$TAG" -eq 48 ] || { echo "hash-cert: not a DER SEQUENCE" >&2; return 1; }
    _tbs_start=$HDR
    # tbsCertificate SEQUENCE (first child of outer)
    read_tlv "$_tbs_start" || return 1
    [ "$TAG" -eq 48 ] || { echo "hash-cert: tbsCertificate not found" >&2; return 1; }
    _tbs_val=$((_tbs_start + HDR))
    # children: [0] version? , serial, sig-alg, issuer, validity, subject
    _p=$_tbs_val
    read_tlv "$_p" || return 1
    if [ "$TAG" -eq 160 ]; then
        _p=$NEXT   # skip [0] EXPLICIT version
        read_tlv "$_p" || return 1
    fi
    # now at serial; subject is 4 elements further
    _i=0
    while [ "$_i" -lt 4 ]; do
        _p=$NEXT
        read_tlv "$_p" || return 1
        _i=$((_i + 1))
    done
    # after the loop TAG/LEN/HDR/NEXT already describe the subject Name
    [ "$TAG" -eq 48 ] || { echo "hash-cert: subject is not a Name SEQUENCE" >&2; return 1; }
    _subj_start=$_p
    _subj_len=$((HDR + LEN))
    hex_substr $((_subj_start * 2)) $((_subj_len * 2)) \
        | xxd -r -p > "$_subj"
    _md5=$(md5sum < "$_subj" | cut -d' ' -f1)
    [ "${#_md5}" -eq 32 ] || { echo "hash-cert: md5sum failed" >&2; return 1; }
    # byte-swap first four bytes: openssl prints %08lx of little-endian ulong
    _b0=$(printf '%s' "$_md5" | cut -c1-2)
    _b1=$(printf '%s' "$_md5" | cut -c3-4)
    _b2=$(printf '%s' "$_md5" | cut -c5-6)
    _b3=$(printf '%s' "$_md5" | cut -c7-8)
    if [ -n "$PEM_OUT" ]; then
        # No fold on Android: wrap with awk instead. Verify by decoding the
        # result back and comparing with the DER we started from, so a broken
        # pipeline can never leave a header-only "certificate" behind.
        _pem_tmp="$PEM_OUT.tmp.$$"
        {
            printf '%s\n' '-----BEGIN CERTIFICATE-----'
            # base64 wraps at 76 by default: join first, then wrap at 64 so
            # the output is canonical PEM (identical to openssl x509 -out).
            base64 < "$_der" 2>/dev/null | tr -d '\n' \
                | awk '{ for (i = 1; i <= length($0); i += 64) print substr($0, i, 64) }'
            printf '%s\n' '-----END CERTIFICATE-----'
        } > "$_pem_tmp" 2>/dev/null
        if ! awk '/-----BEGIN CERTIFICATE-----/{f=1;next}/-----END CERTIFICATE-----/{f=0}f' "$_pem_tmp" 2>/dev/null \
                | base64 -d 2>/dev/null | cmp -s - "$_der"; then
            rm -f "$_pem_tmp"
            echo "hash-cert: cannot write a valid PEM encoding to $PEM_OUT" >&2
            return 1
        fi
        mv "$_pem_tmp" "$PEM_OUT" 2>/dev/null \
            || { rm -f "$_pem_tmp"; echo "hash-cert: cannot write $PEM_OUT" >&2; return 1; }
    fi
    printf '%s%s%s%s.0\n' "$_b3" "$_b2" "$_b1" "$_b0"
    return 0
}

main "$@"

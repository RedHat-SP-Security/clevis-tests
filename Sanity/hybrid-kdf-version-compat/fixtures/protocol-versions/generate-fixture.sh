#!/bin/bash
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   generate-fixture.sh of /CoreOS/clevis/Sanity/hybrid-kdf-version-compat
#   Description: creates a frozen protocol-version fixture binding for
#                the T4.2 backward-compatibility regression phase.
#   Author: Adam Prikryl <aprikryl@redhat.com>
#
#   Copyright (c) 2026 Red Hat, Inc.
#
#   This copyrighted material is made available to anyone wishing
#   to use, modify, copy, or redistribute it subject to the terms
#   and conditions of the GNU General Public License version 2.
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
# Run this ON A MACHINE WITH THE FULL PQC STACK (clevis with the
# tang-pqc pin, jose with ML-KEM-768, tang with /rec-kem) -- e.g. with
# the internal PQC COPR repositories enabled -- and COMMIT the produced
# directory under fixtures/protocol-versions/. The T4.2 test then
# verifies on every build that the frozen binding still decrypts with
# the expected plaintext, catching accidental KDF or protocol
# regressions.
#
# Usage: generate-fixture.sh OUTPUT_DIR [PROTO_VER]   (e.g. ./v1 v1)
#
# The binding bakes http://localhost:45190 into its protected header;
# the JWE protected header is the AAD, so the URL (and therefore the
# port) can never be rewritten afterwards. The test serves the
# committed tang keys on exactly that port.
#
# PROTO_VER selects the protocol version the fixture is labeled with;
# only versions whose KDF construction constants are known here can be
# generated. When the protocol evolves, add the new version's case
# below with the constants merged upstream -- a future binding can
# never be mislabeled as an earlier version.

set -euo pipefail

FIXTURE_PORT=45190
PLAINTEXT="t4.2-fixture-v1-plaintext"

PROTO_VER="${2:-v1}"
case "${PROTO_VER}" in
    v1)
        KEM_ALG="ML-KEM-768"
        KDF_LABEL="NBDE-HYBRID-v1"
        KDF_VERSION_BYTES="00:01"
        KEM_VER="hybrid-v1"
        ;;
    *)
        echo "unknown protocol version '${PROTO_VER}': add its KDF construction constants before generating fixtures for it" >&2
        exit 1
        ;;
esac

OUT="${1:?usage: generate-fixture.sh OUTPUT_DIR [PROTO_VER] (e.g. ./v1 v1)}"
case "${OUT}" in
    /*) ;;
    *) OUT="$(pwd)/${OUT}" ;;
esac

for command in clevis clevis-encrypt-tang-pqc jose jq curl socat ss flock; do
    command -v "${command}" >/dev/null 2>&1 \
        || { echo "missing command: ${command}" >&2; exit 1; }
done
jose jwk gen -i '{"alg":"ML-KEM-768"}' -o /dev/null 2>/dev/null \
    || { echo "jose lacks ML-KEM-768 support" >&2; exit 1; }
tangd="$(command -v tangd 2>/dev/null || true)"
[ -n "${tangd}" ] || tangd=/usr/libexec/tangd
[ -x "${tangd}" ] || { echo "tangd executable not found" >&2; exit 1; }

# Serialize concurrent runs: the fixture port is fixed, so two
# generators (or a generator and a test serving the fixture keys) would
# otherwise race for it and the loser could encrypt against the
# winner's tang server while committing its own keys -- an undecryptable
# fixture. The lock also guards the port pre-check below against a
# check-then-bind race. The lock path is deliberately fixed (never
# TMPDIR-derived) and shared with the test, so processes running under
# different TMPDIR values still serialize on the same shared port. The
# path is predictable, so the open is hardened: the pre-check refuses
# an existing non-regular path, the O_RDWR open (<> rather than >>)
# cannot block on a FIFO swapped in behind the check, and after the
# open the descriptor is verified to point at exactly the lock path --
# a symlink swapped in between the check and the open resolves to a
# different path and is refused. Append mode is not needed: the file
# is only ever flock()ed, never written.
LOCK_FILE="/tmp/clevis-fixture-${FIXTURE_PORT}.lock"
if [ -e "${LOCK_FILE}" ] && [ ! -f "${LOCK_FILE}" ]; then
    echo "lock path ${LOCK_FILE} exists and is not a regular file; refusing to touch it" >&2
    exit 1
fi
exec 9<>"${LOCK_FILE}"
if [ ! -f /proc/self/fd/9 ]; then
    echo "lock path ${LOCK_FILE} is not a regular file" >&2
    exit 1
fi
if [ "$(readlink -f /proc/self/fd/9)" != "${LOCK_FILE}" ]; then
    echo "lock descriptor resolves to $(readlink -f /proc/self/fd/9) instead of ${LOCK_FILE}; refusing a swapped lock path" >&2
    exit 1
fi
# Bounded wait: a stale or maliciously held lock must fail generation
# within a fixed time instead of hanging forever.
if ! flock -w 300 9; then
    echo "could not acquire the fixture lock ${LOCK_FILE} within 300s" >&2
    exit 1
fi

# The existence check runs under the lock: a second invocation that
# waited above must not overwrite the first invocation's completed
# fixture.
if [ -e "${OUT}" ]; then
    echo "refusing to overwrite existing ${OUT}" >&2
    exit 1
fi

# The fixture is built in a private staging directory and published
# with a single rename, so ${OUT} either does not exist or is complete:
# an interrupted generation leaves no partial directory behind (the
# next run does not refuse a leftover), and every key file is created
# inside a mode-0700 mktemp directory that an attacker cannot predict
# or pre-populate with symlinks. The parent of ${OUT} must already
# exist -- it is never created here, so a raced or symlinked path
# cannot be followed.
OUT_PARENT="$(dirname "${OUT}")"
[ -d "${OUT_PARENT}" ] || { echo "output parent ${OUT_PARENT} does not exist" >&2; exit 1; }
STAGE="$(mktemp -d "${OUT_PARENT}/.fixture-gen.XXXXXXXX")"

TMP=""
PID=""
cleanup() {
    if [ -n "${PID}" ]; then
        kill "${PID}" 2>/dev/null || :
        wait "${PID}" 2>/dev/null || :
    fi
    # Catch an orphan from an interruption between starting socat and
    # recording its PID: match on our unique temporary key database
    # path, never on the port (which an unrelated process may hold).
    if [ -n "${TMP}" ]; then
        pkill -f "tangd ${TMP}/db" 2>/dev/null || :
        rm -rf "${TMP}"
    fi
    # if-forms on purpose: a failing '[ ... ] && rm' as the last
    # statement of an EXIT-trap function under 'set -e' would make the
    # whole script exit non-zero even after a successful run (the
    # staging directory is gone once it was published).
    if [ -d "${STAGE}" ]; then
        rm -rf "${STAGE}"
    fi
    return 0
}
trap cleanup EXIT

mkdir -p "${STAGE}/tang-db"
jose jwk gen -i '{"alg":"ES512"}' -o "${STAGE}/tang-db/sig.jwk"
jose jwk gen -i '{"alg":"ECMR"}' -o "${STAGE}/tang-db/exc.jwk"
jose jwk gen -i "{\"alg\":\"${KEM_ALG}\"}" -o "${STAGE}/tang-db/kem.jwk"

TMP="$(mktemp -d)"

# Nothing may listen on the fixture port on ANY address family: the
# binding's URL says localhost, and a foreign listener on ::1 would
# otherwise receive the requests while our IPv4-only socat runs.
if ss -tln 2>/dev/null | grep -q ":${FIXTURE_PORT} "; then
    echo "port ${FIXTURE_PORT} is already in use; free it first" >&2
    exit 1
fi

# Serve from a copy so tangd never writes into the committed key
# material (it may create cache files next to the keys). 9>&- keeps the
# lock out of the listener child: an orphaned socat must not hold the
# lock after this script exits.
cp -r "${STAGE}/tang-db" "${TMP}/db"
nohup socat "tcp4-listen:${FIXTURE_PORT},bind=127.0.0.1,reuseaddr,fork" \
    exec:"${tangd} ${TMP}/db" > "${TMP}/tang.log" 2>&1 9>&- &
PID=$!
# Verify OUR listener holds the port. Without this a process that
# slipped past the pre-check could be mistaken for readiness below and
# the binding would be encrypted against a foreign server.
sleep 1
if ! ss -tlnp 2>/dev/null | grep ":${FIXTURE_PORT} " | grep -q "pid=${PID},"; then
    echo "our socat (pid ${PID}) did not bind port ${FIXTURE_PORT}" >&2
    cat "${TMP}/tang.log" >&2
    exit 1
fi

for i in $(seq 1 30); do
    curl -fsS --connect-timeout 5 --max-time 10 "http://localhost:${FIXTURE_PORT}/adv" > /dev/null 2>&1 && break
    kill -0 "${PID}" 2>/dev/null || { cat "${TMP}/tang.log" >&2; exit 1; }
    sleep 1
done
curl -fsS --connect-timeout 5 --max-time 10 "http://localhost:${FIXTURE_PORT}/version" \
    | jq -e '.features.hybrid_recovery == true' > /dev/null \
    || { echo "tang does not report hybrid_recovery support" >&2; exit 1; }

# localhost must resolve to OUR server: clevis encrypts against
# http://localhost:<port>, and the request could be served by a foreign
# listener on another loopback address. Verify BOTH advertised keys --
# the signing key and the KEM key -- are the ones generated above
# before encrypting anything: a server sharing one key but not the
# other would produce a fixture the committed tang-db cannot decrypt.
adv_sig="$(curl -fsS --connect-timeout 5 --max-time 10 "http://localhost:${FIXTURE_PORT}/adv" \
    | jq -j -r '.payload' | jose b64 dec -i- \
    | jq -c '.keys[] | select(.alg == "ES512")' | head -1)"
adv_sig_thp="$(printf '%s' "${adv_sig}" | jose jwk thp -i-)"
own_sig_thp="$(jose jwk thp -i "${STAGE}/tang-db/sig.jwk")"
if [ -z "${adv_sig_thp}" ] || [ "${adv_sig_thp}" != "${own_sig_thp}" ]; then
    echo "the tang answering on localhost:${FIXTURE_PORT} does not advertise the generated signing key" >&2
    exit 1
fi
adv_kem="$(curl -fsS --connect-timeout 5 --max-time 10 "http://localhost:${FIXTURE_PORT}/adv-kem?alg=${KEM_ALG}" \
    | jq -j -r '.payload' | jose b64 dec -i- \
    | jq -c '.keys[]? | select(.alg == "'"${KEM_ALG}"'")' | head -1)"
adv_kem_thp="$(printf '%s' "${adv_kem}" | jose jwk thp -i-)"
own_kem_thp="$(jose jwk thp -i "${STAGE}/tang-db/kem.jwk")"
if [ -z "${adv_kem_thp}" ] || [ "${adv_kem_thp}" != "${own_kem_thp}" ]; then
    echo "the tang answering on localhost:${FIXTURE_PORT} does not advertise the generated KEM key" >&2
    exit 1
fi

printf '%s' "${PLAINTEXT}" > "${STAGE}/expected.txt"
clevis encrypt tang-pqc \
    "{\"url\":\"http://localhost:${FIXTURE_PORT}\",\"alg\":\"${KEM_ALG}\"}" \
    -y < "${STAGE}/expected.txt" > "${STAGE}/binding.jwe"
clevis decrypt < "${STAGE}/binding.jwe" | cmp -s - "${STAGE}/expected.txt" \
    || { echo "round-trip verification of the frozen binding failed" >&2; exit 1; }

# The binding must actually carry the requested protocol version's
# persisted markers: the stored KEM algorithm plus the complete set of
# v1 header parameters (kid, kem_kid, epk, clevis_kem_ct, ek_digest).
# The /rec-kem kem_ver itself is not persisted in the JWE, so these
# persisted markers are the binding-level protocol fingerprint; a
# client emitting a different shape than PROTO_VER must be refused
# rather than silently labeled.
binding_alg="$(jose jwe fmt -i- < "${STAGE}/binding.jwe" \
    | jose fmt -j- -Og protected -u- | jose b64 dec -i- \
    | jose fmt -j- -Og clevis -Og tang-pqc -Og alg -u-)"
if [ "${binding_alg}" != "${KEM_ALG}" ]; then
    echo "the generated binding uses KEM algorithm '${binding_alg}' instead of the '${KEM_ALG}' required by protocol version ${PROTO_VER}" >&2
    exit 1
fi
binding_hdr="$(jose jwe fmt -i- < "${STAGE}/binding.jwe" \
    | jose fmt -j- -Og protected -u- | jose b64 dec -i-)"
for marker in kid kem_kid epk; do
    if ! printf '%s' "${binding_hdr}" | jose fmt -j- -Og "${marker}" -o- >/dev/null 2>&1; then
        echo "the generated binding lacks the ${marker} header parameter required by protocol version ${PROTO_VER}" >&2
        exit 1
    fi
done
for marker in clevis_kem_ct ek_digest; do
    if ! printf '%s' "${binding_hdr}" | jose fmt -j- -Og clevis -Og tang-pqc -Og "${marker}" -o- >/dev/null 2>&1; then
        echo "the generated binding lacks the clevis.tang-pqc.${marker} field required by protocol version ${PROTO_VER}" >&2
        exit 1
    fi
done

jq -n \
    --arg clevis "$(rpm -q clevis 2>/dev/null || echo unknown)" \
    --arg jose "$(rpm -q jose 2>/dev/null || echo unknown)" \
    --arg tang "$(rpm -q tang 2>/dev/null || echo unknown)" \
    --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg url "http://localhost:${FIXTURE_PORT}" \
    --arg kdf_label "${KDF_LABEL}" \
    --arg kdf_version_bytes "${KDF_VERSION_BYTES}" \
    --arg kem_ver "${KEM_VER}" \
    --arg suite "ECMR+${KEM_ALG}" \
    '{
        protocol: {
            kdf_label: $kdf_label,
            kdf_version_bytes: $kdf_version_bytes,
            kem_ver: $kem_ver,
            suite: $suite
        },
        tang_url: $url,
        created: $date,
        created_with: { clevis: $clevis, jose: $jose, tang: $tang }
    }' > "${STAGE}/metadata.json"

kill "${PID}"
wait "${PID}" 2>/dev/null || true
PID=""

# Publish the completed fixture atomically. The rename replaces an
# empty directory or a symlink at ${OUT} without following it, and
# fails on a non-empty directory; the re-check plus the verification
# below keep a lost race from being mistaken for success.
if [ -e "${OUT}" ]; then
    if [ ! -d "${OUT}" ] || [ -n "$(ls -A "${OUT}" 2>/dev/null)" ]; then
        echo "refusing to publish: ${OUT} appeared during generation" >&2
        exit 1
    fi
fi
if ! mv -T "${STAGE}" "${OUT}" 2>/dev/null; then
    echo "could not publish the fixture to ${OUT}" >&2
    exit 1
fi
[ -f "${OUT}/metadata.json" ] \
    || { echo "published fixture at ${OUT} is incomplete" >&2; exit 1; }

echo "Fixture written to ${OUT}"
echo "Commit it under fixtures/protocol-versions/ without further changes."

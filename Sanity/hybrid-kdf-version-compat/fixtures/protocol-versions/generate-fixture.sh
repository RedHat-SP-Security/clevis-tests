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
# Usage: generate-fixture.sh OUTPUT_DIR   (e.g. ./v1)
#
# The binding bakes http://localhost:45190 into its protected header;
# the JWE protected header is the AAD, so the URL (and therefore the
# port) can never be rewritten afterwards. The test serves the
# committed tang keys on exactly that port.

set -euo pipefail

FIXTURE_PORT=45190
KEM_ALG="ML-KEM-768"
PLAINTEXT="t4.2-fixture-v1-plaintext"

OUT="${1:?usage: generate-fixture.sh OUTPUT_DIR (e.g. ./v1)}"
case "${OUT}" in
    /*) ;;
    *) OUT="$(pwd)/${OUT}" ;;
esac
if [ -e "${OUT}" ]; then
    echo "refusing to overwrite existing ${OUT}" >&2
    exit 1
fi

for command in clevis clevis-encrypt-tang-pqc jose jq curl socat ss; do
    command -v "${command}" >/dev/null 2>&1 \
        || { echo "missing command: ${command}" >&2; exit 1; }
done
jose jwk gen -i '{"alg":"ML-KEM-768"}' -o /dev/null 2>/dev/null \
    || { echo "jose lacks ML-KEM-768 support" >&2; exit 1; }
tangd="$(command -v tangd 2>/dev/null || true)"
[ -n "${tangd}" ] || tangd=/usr/libexec/tangd
[ -x "${tangd}" ] || { echo "tangd executable not found" >&2; exit 1; }
if ss -tln | grep -q ":${FIXTURE_PORT} "; then
    echo "port ${FIXTURE_PORT} is already in use; free it first" >&2
    exit 1
fi

mkdir -p "${OUT}/tang-db"
jose jwk gen -i '{"alg":"ES512"}' -o "${OUT}/tang-db/sig.jwk"
jose jwk gen -i '{"alg":"ECMR"}' -o "${OUT}/tang-db/exc.jwk"
jose jwk gen -i "{\"alg\":\"${KEM_ALG}\"}" -o "${OUT}/tang-db/kem.jwk"

TMP="$(mktemp -d)"
PID=""
cleanup() {
    if [ -n "${PID}" ]; then
        kill "${PID}" 2>/dev/null || :
        wait "${PID}" 2>/dev/null || :
    fi
    rm -rf "${TMP}"
}
trap cleanup EXIT

# Serve from a copy so tangd never writes into the committed key
# material (it may create cache files next to the keys).
cp -r "${OUT}/tang-db" "${TMP}/db"
nohup socat "tcp4-listen:${FIXTURE_PORT},bind=127.0.0.1,reuseaddr,fork" \
    exec:"${tangd} ${TMP}/db" > "${TMP}/tang.log" 2>&1 &
PID=$!

for i in $(seq 1 30); do
    curl -fsS "http://localhost:${FIXTURE_PORT}/adv" > /dev/null 2>&1 && break
    kill -0 "${PID}" 2>/dev/null || { cat "${TMP}/tang.log" >&2; exit 1; }
    sleep 1
done
curl -fsS "http://localhost:${FIXTURE_PORT}/version" \
    | jq -e '.features.hybrid_recovery == true' > /dev/null \
    || { echo "tang does not report hybrid_recovery support" >&2; exit 1; }

printf '%s' "${PLAINTEXT}" > "${OUT}/expected.txt"
clevis encrypt tang-pqc \
    "{\"url\":\"http://localhost:${FIXTURE_PORT}\",\"alg\":\"${KEM_ALG}\"}" \
    -y < "${OUT}/expected.txt" > "${OUT}/binding.jwe"
clevis decrypt < "${OUT}/binding.jwe" | cmp -s - "${OUT}/expected.txt" \
    || { echo "round-trip verification of the frozen binding failed" >&2; exit 1; }

jq -n \
    --arg clevis "$(rpm -q clevis 2>/dev/null || echo unknown)" \
    --arg jose "$(rpm -q jose 2>/dev/null || echo unknown)" \
    --arg tang "$(rpm -q tang 2>/dev/null || echo unknown)" \
    --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg url "http://localhost:${FIXTURE_PORT}" \
    '{
        protocol: {
            kdf_label: "NBDE-HYBRID-v1",
            kdf_version_bytes: "00:01",
            kem_ver: "hybrid-v1",
            suite: "ECMR+ML-KEM-768"
        },
        tang_url: $url,
        created: $date,
        created_with: { clevis: $clevis, jose: $jose, tang: $tang }
    }' > "${OUT}/metadata.json"

kill "${PID}"
wait "${PID}" 2>/dev/null || true
PID=""

echo "Fixture written to ${OUT}"
echo "Commit it under fixtures/protocol-versions/ without further changes."

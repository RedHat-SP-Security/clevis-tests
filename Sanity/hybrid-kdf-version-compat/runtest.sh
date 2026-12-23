#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/hybrid-kdf-version-compat
#   Description: T4.2 backward-compatibility coverage for the hybrid
#                tang-pqc pin. The KDF is the principal compatibility
#                risk: a KDF dispatch bug silently derives the wrong
#                disk key, leaving the disk permanently locked with no
#                error to diagnose. Verifies that bindings created under
#                one protocol/KDF version stay recoverable, that
#                mixed-version bindings coexist, and that KDF
#                mismatches fail loudly instead of deriving a wrong key.
#   Author: Adam Prikryl <aprikryl@redhat.com>
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   Copyright (c) 2026 Red Hat, Inc.
#
#   This copyrighted material is made available to anyone wishing
#   to use, modify, copy, or redistribute it subject to the terms
#   and conditions of the GNU General Public License version 2.
#
#   This program is distributed in the hope that it will be
#   useful, but WITHOUT ANY WARRANTY; without even the implied
#   warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR
#   PURPOSE. See the GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program; if not, write to the Free Software
#   Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston,
#   MA 02110-1301, USA.
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

. /usr/share/beakerlib/beakerlib.sh || exit 1

KEM_ALG="ML-KEM-768"
# A KEM algorithm the client accepts as well-formed but the running
# tang does not offer: a binding whose stored algorithm disagrees with
# the server key must abort recovery (possible downgrade), never
# silently continue with either algorithm.
FOREIGN_KEM_ALG="ML-KEM-1024"
# Protocol version of the merged /rec-kem recovery protocol.
KEM_VER="hybrid-v1"
# Port the frozen-fixture tang server must listen on. The fixture
# binding bakes http://localhost:<port> into its protected header and
# the protected header is the JWE AAD, so the URL can never be
# rewritten after generation: the test must serve the fixture keys on
# exactly this port.
FIXTURE_TANG_PORT=45190
# Passphrase shared by all temporary LUKS2 images; written to a key
# file once so luksFormat and "clevis luks bind -k" always use
# identical key bytes.
LUKS_PASSPHRASE="pqc-test-passphrase"
TMP_DIR=""
TANG_DB=""
TANG_PORT=""
TANG_URL=""
MAPPER_PREFIX="clevis-t4-2-$$"
CLEANUP_DONE=0
FIXTURES_DIR=""
FIXTURE_TANG_STARTED=0

cleanup() {
    local exit_status=$?
    [[ "${CLEANUP_DONE}" == "1" ]] && return "${exit_status}"
    CLEANUP_DONE=1

    for mapper in mixed-ec mixed-kem mixed-all mismatch marker marker-restore
    do
        mapper="${MAPPER_PREFIX}-${mapper}"
        cryptsetup close "${mapper}" 2>/dev/null || :
    done

    # A fixture tang server left behind by an aborted fixture phase.
    if [[ "${FIXTURE_TANG_STARTED:-0}" == "1" ]]; then
        stop_tang_http "${FIXTURE_TANG_PORT}" 2>/dev/null || :
        FIXTURE_TANG_STARTED=0
    fi

    if [[ -n "${TANG_PORT}" ]]; then
        stop_tang_http "${TANG_PORT}" 2>/dev/null || :
        TANG_PORT=""
    fi

    stop_tang_fault_proxy 2>/dev/null || :

    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
        TMP_DIR=""
    fi
    return "${exit_status}"
}
trap cleanup EXIT

# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
# JWE and LUKS2 token tampering helpers (T4.2 specific)
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

# Rewrite the protected header of the general-format JWE file $1 with
# jq filter $2 (applied to the decoded header JSON), leaving every
# other member untouched.
tamper_jwe_header() { # JWE_FILE JQ_FILTER
    local jwe_file="$1" filter="$2"
    local tmp_prot="${jwe_file}.prot" tmp_jwe="${jwe_file}.new"
    jq -j '.protected' "${jwe_file}" | jose b64 dec -i- | jq "${filter}" \
        | jose b64 enc -I- -o- > "${tmp_prot}"
    jq --rawfile prot "${tmp_prot}" '.protected = $prot' "${jwe_file}" > "${tmp_jwe}"
    mv "${tmp_jwe}" "${jwe_file}"
    rm -f "${tmp_prot}"
}

# Emit the compact form of the general-format JWE file $1 on stdout.
# clevis decrypt reads compact JWEs from stdin, so tampered bindings
# must be converted back before decryption.
jwe_general_to_compact() { # GENERAL_FILE
    jq -j '[.protected, (.encrypted_key // ""), .iv, .ciphertext, .tag] | join(".")' "$1"
}

# Save the general-format JWE stored in clevis token $2 of LUKS2
# device $1 into file $3.
export_token_jwe() { # DEVICE TOKEN_ID OUT_FILE
    cryptsetup token export --token-id "$2" "$1" | jq '.jwe' > "$3"
}

# Replace the JWE stored in clevis token $2 of LUKS2 device $1 with the
# general-format JWE file $3, keeping the token's keyslot links.
import_token_jwe() { # DEVICE TOKEN_ID JWE_FILE
    local device="$1" token_id="$2" jwe_file="$3"
    local tmp_old="${jwe_file}.token-old" tmp_new="${jwe_file}.token-new"
    cryptsetup token export --token-id "${token_id}" "${device}" > "${tmp_old}"
    jq -n --slurpfile old "${tmp_old}" --slurpfile jwe "${jwe_file}" \
        '($old[0] | .jwe = $jwe[0])' > "${tmp_new}"
    cryptsetup token import --token-id "${token_id}" --token-replace \
        --json-file "${tmp_new}" "${device}"
    rm -f "${tmp_old}" "${tmp_new}"
}

# Echo the token id of the clevis token whose stored pin is $2 on LUKS2
# device $1; fails when no such token exists.
token_id_for_pin() { # DEVICE PIN
    local device="$1" pin="$2" tokid prot found=""
    local meta="${TMP_DIR}/tokens-$(basename "${device}").json"
    cryptsetup luksDump --dump-json-metadata "${device}" > "${meta}"
    for tokid in $(jq -r '.tokens // {} | keys[]' "${meta}"); do
        [ "$(jq -r --arg t "${tokid}" '.tokens[$t].type // empty' "${meta}")" = "clevis" ] || continue
        prot="$(jq -j --arg t "${tokid}" '.tokens[$t].jwe.protected' "${meta}" | jose b64 dec -i-)"
        if [ "$(jq -r '.clevis.pin // empty' <<< "${prot}")" = "${pin}" ]; then
            found="${tokid}"
            break
        fi
    done
    [ -n "${found}" ] || return 1
    echo "${found}"
}

# Creates a passphrase-protected LUKS2 image at path $1.
create_luks2_image() { # PATH
    rlRun "dd if=/dev/zero of='$1' bs=1M count=64 status=none" 0 "Create temporary LUKS2 image"
    rlRun "cryptsetup luksFormat --type luks2 --batch-mode --key-file '${TMP_DIR}/luks.pass' '$1'" 0 "Format temporary LUKS2 image"
}

# Runs `clevis luks unlock` on device $1 expecting failure: asserts the
# failure, that no mapper $2 remains and that an error message was
# produced into file $3.
unlock_must_fail() { # DEVICE MAPPER OUT_FILE
    local device="$1" mapper="$2" out="$3"
    if clevis luks unlock -d "${device}" -n "${mapper}" > "${out}" 2>&1; then
        rlFail "Unlock unexpectedly succeeded for ${device}"
        cryptsetup close "${mapper}" 2>/dev/null || :
        return 1
    fi
    rlPass "Unlock failed as expected"
    rlRun "cryptsetup status '${mapper}'" 1-255 "No mapper remains after the failed unlock"
    rlAssertGreater "Failed unlock produced an error message" "$(wc -c < "${out}")" 0
    return 0
}

# Asserts the LUKS2 header of device $1 is byte-identical to the
# backup file $2.
assert_header_unchanged() { # DEVICE BACKUP
    local device="$1" backup="$2" after="${backup}.after"
    rlRun "cryptsetup luksHeaderBackup '${device}' --header-backup-file '${after}'" 0 "Back up LUKS header after the attempt"
    if cmp -s "${backup}" "${after}"; then
        rlPass "LUKS header unchanged"
    else
        rlFail "LUKS header changed"
    fi
    rm -f "${after}"
}

# Proves the keyslot of device $1 is intact after a rejected attempt:
# the passphrase must still activate the volume as mapper $2.
assert_passphrase_still_opens() { # DEVICE MAPPER
    local device="$1" mapper="$2"
    rlRun "cryptsetup open --key-file '${TMP_DIR}/luks.pass' '${device}' '${mapper}'" 0 "The passphrase still opens the volume"
    rlRun "cryptsetup close '${mapper}'" 0 "Close the passphrase mapper"
}

rlJournalStart
    rlPhaseStartSetup
        rlRun ". ../../TestHelpers/utils.sh" 0 "Load shared Tang helpers"
        for command in clevis clevis-luks-bind clevis-encrypt-tang-pqc clevis-decrypt jose curl jq python3 cryptsetup socat fuser; do
            if ! command -v "${command}" >/dev/null 2>&1; then
                rlDie "Required T4.2 command '${command}' is missing; install the production Clevis PQC package and test dependencies"
            fi
        done
        for package in clevis clevis-luks clevis-pin-tang-pqc tang jose; do
            rlLogInfo "$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE} built %{BUILDTIME:date}\n' "${package}" 2>&1)"
        done

        FIXTURES_DIR="$(pwd)/fixtures/protocol-versions"
        rlLogInfo "Frozen fixture directory: ${FIXTURES_DIR}"

        TMP_DIR="$(mktemp -d)" || rlDie "Could not create temporary directory"
        TANG_DB="${TMP_DIR}/tang/db"
        rlRun "mkdir -p '${TANG_DB}'" 0 "Create temporary Tang key database"
        printf '%s\n' "${LUKS_PASSPHRASE}" > "${TMP_DIR}/luks.pass"

        # Shared helper from TestHelpers/utils.sh: generates the sig and
        # exc keys plus the ML-KEM-768 key; --require-kem fails the test
        # when the installed jose cannot provide hybrid keys.
        gen_tang_keys --require-kem "${TANG_DB}" || rlDie "T4.2 requires a jose build with ML-KEM-768 support"
        # Called directly (not in a command substitution) so the PID
        # bookkeeping in stop_tang_http keeps working; the port also
        # lands in the global TANG_HTTP_PORT.
        start_tang_http "${TANG_DB}" "" "${TMP_DIR}/tang.log" || rlDie "Temporary Tang server did not start"
        TANG_PORT="${TANG_HTTP_PORT}"
        TANG_URL="http://localhost:${TANG_PORT}"

        VERSION="$(curl -fsS "${TANG_URL}/version")" || rlDie "Local Tang /version endpoint is unavailable"
        if [[ "$(jq -r '.features.hybrid_recovery // false' <<< "${VERSION}")" != "true" ]]; then
            rlDie "Local Tang does not report hybrid recovery support"
        fi
        rlLogInfo "Tang reports version $(jq -r '.tang_version // empty' <<< "${VERSION}") with hybrid recovery"

        start_tang_fault_proxy "${TANG_URL}" || rlDie "Tang fault proxy did not start"
        rlLogInfo "Started local Tang at ${TANG_URL} and the fault proxy at ${TANG_PROXY_URL}"
        PQC_CONFIG="$(printf '{"url":"%s","alg":"%s"}' "${TANG_URL}" "${KEM_ALG}")"
        PROXY_PQC_CONFIG="$(printf '{"url":"%s","alg":"%s"}' "${TANG_PROXY_URL}" "${KEM_ALG}")"
        CLASSICAL_CONFIG="$(printf '{"url":"%s"}' "${TANG_URL}")"
    rlPhaseEnd

    rlPhaseStartTest "KDF dispatch selects the hybrid v1 construction"
        printf '%s' "hybrid v1 dispatch plaintext" > "${TMP_DIR}/pqc-plain"
        rlRun "clevis encrypt tang-pqc '${PQC_CONFIG}' -y < '${TMP_DIR}/pqc-plain' > '${TMP_DIR}/pqc.jwe'" 0 "Encrypt with the hybrid tang-pqc pin"
        rlRun "jose jwe fmt -i- < '${TMP_DIR}/pqc.jwe' > '${TMP_DIR}/pqc-general.json'" 0 "Convert the hybrid binding to general format"
        rlRun "save_jwe_header '${TMP_DIR}/pqc-general.json' '${TMP_DIR}/pqc-hdr.json'" 0 "Decode the hybrid binding header"
        rlAssertEquals "The pin selects the tang-pqc parser" "tang-pqc" "$(jq -r '.clevis.pin' "${TMP_DIR}/pqc-hdr.json")"
        rlAssertEquals "The binding records the KEM algorithm of the v1 suite" "${KEM_ALG}" "$(jq -r '.clevis."tang-pqc".alg // empty' "${TMP_DIR}/pqc-hdr.json")"
        rlAssertEquals "ECMR and KEM thumbprints are bound into the KDF info" "true" "$(jq -r '.kid and .kem_kid' "${TMP_DIR}/pqc-hdr.json")"
        rlAssertEquals "The client EC public key is persisted" "true" "$(jq -r 'has("epk")' "${TMP_DIR}/pqc-hdr.json")"
        rlAssertEquals "The KEM ciphertext is persisted" "true" "$(jq -r '.clevis."tang-pqc" | has("clevis_kem_ct")' "${TMP_DIR}/pqc-hdr.json")"
        rlAssertEquals "The KEM shared-secret digest is persisted" "true" "$(jq -r '.clevis."tang-pqc" | has("ek_digest")' "${TMP_DIR}/pqc-hdr.json")"
        rlRun "clevis decrypt < '${TMP_DIR}/pqc.jwe' > '${TMP_DIR}/pqc-plain.out'" 0 "The v1 KDF dispatch decrypts the hybrid binding"
        rlRun "cmp -s '${TMP_DIR}/pqc-plain' '${TMP_DIR}/pqc-plain.out'" 0 "Hybrid round-trip plaintext matches"

        printf '%s' "classical dispatch plaintext" > "${TMP_DIR}/ec-plain"
        rlRun "clevis encrypt tang '${CLASSICAL_CONFIG}' -y < '${TMP_DIR}/ec-plain' > '${TMP_DIR}/ec.jwe'" 0 "Encrypt with the classical tang pin"
        rlRun "jose jwe fmt -i- < '${TMP_DIR}/ec.jwe' > '${TMP_DIR}/ec-general.json'" 0 "Convert the classical binding to general format"
        rlRun "save_jwe_header '${TMP_DIR}/ec-general.json' '${TMP_DIR}/ec-hdr.json'" 0 "Decode the classical binding header"
        rlAssertEquals "The pin selects the classical tang parser" "tang" "$(jq -r '.clevis.pin' "${TMP_DIR}/ec-hdr.json")"
        rlAssertEquals "The classical binding carries no KEM material" "false" "$(jq -r 'has("kem_kid")' "${TMP_DIR}/ec-hdr.json")"
        rlRun "clevis decrypt < '${TMP_DIR}/ec.jwe' > '${TMP_DIR}/ec-plain.out'" 0 "The classical dispatch decrypts the ECDH-ES binding"
        rlRun "cmp -s '${TMP_DIR}/ec-plain' '${TMP_DIR}/ec-plain.out'" 0 "Classical round-trip plaintext matches"
    rlPhaseEnd

    rlPhaseStartTest "Client rejects a foreign /rec-kem protocol version"
        printf '%s' "foreign version plaintext" > "${TMP_DIR}/ver-plain"
        rlRun "clevis encrypt tang-pqc '${PROXY_PQC_CONFIG}' -y < '${TMP_DIR}/ver-plain' > '${TMP_DIR}/ver.jwe'" 0 "Bind through the passthrough fault proxy"
        rlRun "clevis decrypt < '${TMP_DIR}/ver.jwe' > '${TMP_DIR}/ver-plain.out'" 0 "Control: the binding decrypts in passthrough mode"
        rlRun "cmp -s '${TMP_DIR}/ver-plain' '${TMP_DIR}/ver-plain.out'" 0 "Control plaintext matches"

        printf 'tamper-kem-ver\n' > "${TANG_PROXY_MODE_FILE}"
        : > "${TANG_PROXY_EVENTS}"
        if clevis decrypt < "${TMP_DIR}/ver.jwe" > "${TMP_DIR}/ver-tampered.out" 2> "${TMP_DIR}/ver-tampered.err"; then
            rlFail "Decrypt accepted a foreign /rec-kem protocol version"
        else
            rlPass "Decrypt rejected the foreign /rec-kem protocol version"
            rlLogInfo "Expected decrypt error: $(<"${TMP_DIR}/ver-tampered.err")"
            rlRun "grep -qi 'kem_ver' '${TMP_DIR}/ver-tampered.err'" 0 "The error identifies the protocol version field"
            rlRun "grep -qi '${KEM_VER}' '${TMP_DIR}/ver-tampered.err'" 0 "The error names the client's ${KEM_VER} protocol version"
            rlRun "grep -qi 'downgrade' '${TMP_DIR}/ver-tampered.err'" 0 "The error names the version conflict"
            rlAssertEquals "No plaintext was emitted from the rejected attempt" "0" "$(wc -c < "${TMP_DIR}/ver-tampered.out")"
        fi
        rlRun "grep -Eq '(^|[[:space:]])POST /rec-kem/' '${TANG_PROXY_EVENTS}'" 0 "KEM recovery was attempted before the rejection"

        printf 'passthrough\n' > "${TANG_PROXY_MODE_FILE}"
        rlRun "clevis decrypt < '${TMP_DIR}/ver.jwe' > '${TMP_DIR}/ver-plain.out'" 0 "Control: passthrough decrypt still succeeds after the rejection"
        rlRun "cmp -s '${TMP_DIR}/ver-plain' '${TMP_DIR}/ver-plain.out'" 0 "Control plaintext still matches"
    rlPhaseEnd

    rlPhaseStartTest "Mixed-protocol bindings coexist on one LUKS2 volume"
        MIX_DEVICE="${TMP_DIR}/mixed-luks.img"
        create_luks2_image "${MIX_DEVICE}"
        rlRun "clevis luks bind -y -f -k '${TMP_DIR}/luks.pass' -d '${MIX_DEVICE}' tang '${CLASSICAL_CONFIG}'" 0 "Bind the classical ECDH-ES protocol into a first slot"
        rlRun "clevis luks bind -y -f -k '${TMP_DIR}/luks.pass' -d '${MIX_DEVICE}' tang-pqc '${PQC_CONFIG}'" 0 "Bind the hybrid v1 protocol into a second slot"
        rlRun "clevis luks list -d '${MIX_DEVICE}' > '${TMP_DIR}/mixed-list.txt'" 0 "List the mixed bindings"
        rlRun "grep -Eq '^[[:space:]]*[0-9]+:[[:space:]]+tang([[:space:]]|$)' '${TMP_DIR}/mixed-list.txt'" 0 "The classical tang binding is listed"
        rlRun "grep -Eq '^[[:space:]]*[0-9]+:[[:space:]]+tang-pqc([[:space:]]|$)' '${TMP_DIR}/mixed-list.txt'" 0 "The hybrid tang-pqc binding is listed"

        TOK_CLASSICAL="$(token_id_for_pin "${MIX_DEVICE}" tang)" \
            || rlFail "No classical tang token found on the mixed volume"
        TOK_HYBRID="$(token_id_for_pin "${MIX_DEVICE}" tang-pqc)" \
            || rlFail "No hybrid tang-pqc token found on the mixed volume"
        rlAssertNotEquals "The two bindings use separate tokens" "${TOK_CLASSICAL}" "${TOK_HYBRID}"

        rlRun "cryptsetup open --token-id '${TOK_CLASSICAL}' --token-only -q '${MIX_DEVICE}' '${MAPPER_PREFIX}-mixed-ec' </dev/null" 0 "The classical slot unlocks through its own token"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-mixed-ec'" 0 "Close the classical mapper"
        rlRun "cryptsetup open --token-id '${TOK_HYBRID}' --token-only -q '${MIX_DEVICE}' '${MAPPER_PREFIX}-mixed-kem' </dev/null" 0 "The hybrid slot unlocks through its own token"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-mixed-kem'" 0 "Close the hybrid mapper"
        rlRun "clevis luks unlock -d '${MIX_DEVICE}' -n '${MAPPER_PREFIX}-mixed-all'" 0 "Whole-volume unlock succeeds with both bindings present"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-mixed-all'" 0 "Close the whole-volume mapper"
    rlPhaseEnd

    rlPhaseStartTest "KDF mismatches fail loudly and never derive a wrong key"
        printf '%s' "mismatch plaintext" > "${TMP_DIR}/mis-plain"
        rlRun "clevis encrypt tang-pqc '${PROXY_PQC_CONFIG}' -y < '${TMP_DIR}/mis-plain' > '${TMP_DIR}/mis.jwe'" 0 "Bind through the fault proxy for the mismatch checks"
        rlRun "jose jwe fmt -i- < '${TMP_DIR}/mis.jwe' > '${TMP_DIR}/mis-general.json'" 0 "Convert the mismatch binding to general format"

        # (a) Tampered KEM algorithm: the suite is derived from the
        # verified server key, so a disagreement with the stored
        # algorithm must abort recovery before the KEM channel is
        # used -- never continue silently with either algorithm.
        cp "${TMP_DIR}/mis-general.json" "${TMP_DIR}/mis-alg.json"
        rlRun "tamper_jwe_header '${TMP_DIR}/mis-alg.json' '.clevis.\"tang-pqc\".alg = \"${FOREIGN_KEM_ALG}\"'" 0 "Tamper the stored KEM algorithm to ${FOREIGN_KEM_ALG}"
        : > "${TANG_PROXY_EVENTS}"
        jwe_general_to_compact "${TMP_DIR}/mis-alg.json" > "${TMP_DIR}/mis-alg-compact.jwe"
        if clevis decrypt < "${TMP_DIR}/mis-alg-compact.jwe" > "${TMP_DIR}/mis-alg.out" 2> "${TMP_DIR}/mis-alg.err"; then
            rlFail "Decrypt succeeded with a mismatched KEM algorithm"
        else
            rlPass "Decrypt failed with a mismatched KEM algorithm"
            rlLogInfo "Expected decrypt error: $(<"${TMP_DIR}/mis-alg.err")"
            rlRun "grep -qi 'KEM algorithm mismatch' '${TMP_DIR}/mis-alg.err'" 0 "The error identifies the KEM algorithm mismatch"
            rlRun "grep -qi 'downgrade' '${TMP_DIR}/mis-alg.err'" 0 "The error names the possible downgrade"
            rlAssertEquals "No plaintext was emitted from the mismatched binding" "0" "$(wc -c < "${TMP_DIR}/mis-alg.out")"
        fi
        rlRun "grep -Eq '(^|[[:space:]])POST /rec-kem/' '${TANG_PROXY_EVENTS}'" 1-255 "KEM recovery was never attempted with the wrong algorithm"

        # (b) Corrupted KEM ciphertext: ML-KEM decapsulation of a
        # valid-size but tampered ciphertext silently yields a wrong
        # shared secret, so only the A256GCM tag can catch it. The
        # derivation must fail there -- loudly, with no plaintext.
        cp "${TMP_DIR}/mis-general.json" "${TMP_DIR}/mis-ct.json"
        rlRun "tamper_jwe_header '${TMP_DIR}/mis-ct.json' '.clevis.\"tang-pqc\".clevis_kem_ct = (.clevis.\"tang-pqc\".clevis_kem_ct | if startswith(\"A\") then \"B\" + .[1:] else \"A\" + .[1:] end)'" 0 "Corrupt the stored KEM ciphertext"
        jwe_general_to_compact "${TMP_DIR}/mis-ct.json" > "${TMP_DIR}/mis-ct-compact.jwe"
        if clevis decrypt < "${TMP_DIR}/mis-ct-compact.jwe" > "${TMP_DIR}/mis-ct.out" 2> "${TMP_DIR}/mis-ct.err"; then
            rlFail "Decrypt succeeded with a corrupted KEM ciphertext"
        else
            rlPass "Decrypt failed with a corrupted KEM ciphertext (wrong key rejected by the AEAD tag)"
            rlLogInfo "Expected decrypt error: $(<"${TMP_DIR}/mis-ct.err")"
            rlAssertEquals "No plaintext was emitted from the corrupted binding" "0" "$(wc -c < "${TMP_DIR}/mis-ct.out")"
        fi
    rlPhaseEnd

    rlPhaseStartTest "KDF mismatch at the LUKS level leaves no partial state"
        MISMATCH_DEVICE="${TMP_DIR}/mismatch-luks.img"
        create_luks2_image "${MISMATCH_DEVICE}"
        rlRun "clevis luks bind -y -f -k '${TMP_DIR}/luks.pass' -d '${MISMATCH_DEVICE}' tang-pqc '${PQC_CONFIG}'" 0 "Bind the hybrid pin for the LUKS-level mismatch check"
        TOK_MISMATCH="$(token_id_for_pin "${MISMATCH_DEVICE}" tang-pqc)" \
            || rlFail "No hybrid tang-pqc token found on the mismatch volume"

        export_token_jwe "${MISMATCH_DEVICE}" "${TOK_MISMATCH}" "${TMP_DIR}/mismatch-token.jwe"
        rlRun "tamper_jwe_header '${TMP_DIR}/mismatch-token.jwe' '.clevis.\"tang-pqc\".alg = \"${FOREIGN_KEM_ALG}\"'" 0 "Tamper the stored KEM algorithm to ${FOREIGN_KEM_ALG} in the LUKS token"
        import_token_jwe "${MISMATCH_DEVICE}" "${TOK_MISMATCH}" "${TMP_DIR}/mismatch-token.jwe"
        rlRun "cryptsetup luksHeaderBackup '${MISMATCH_DEVICE}' --header-backup-file '${TMP_DIR}/mismatch-before.bin'" 0 "Back up LUKS header after the tampering"

        unlock_must_fail "${MISMATCH_DEVICE}" "${MAPPER_PREFIX}-mismatch" "${TMP_DIR}/mismatch-unlock.out"
        rlRun "grep -qi 'KEM algorithm mismatch' '${TMP_DIR}/mismatch-unlock.out'" 0 "The unlock error identifies the KDF mismatch"
        assert_header_unchanged "${MISMATCH_DEVICE}" "${TMP_DIR}/mismatch-before.bin"
        assert_passphrase_still_opens "${MISMATCH_DEVICE}" "${MAPPER_PREFIX}-mismatch"
    rlPhaseEnd

    rlPhaseStartTest "Tampered binding markers are rejected without metadata damage"
        MARKER_DEVICE="${TMP_DIR}/marker-luks.img"
        create_luks2_image "${MARKER_DEVICE}"
        rlRun "clevis luks bind -y -f -k '${TMP_DIR}/luks.pass' -d '${MARKER_DEVICE}' tang-pqc '${PQC_CONFIG}'" 0 "Bind the hybrid pin for the marker tampering checks"
        TOK_MARKER="$(token_id_for_pin "${MARKER_DEVICE}" tang-pqc)" \
            || rlFail "No hybrid tang-pqc token found on the marker volume"
        export_token_jwe "${MARKER_DEVICE}" "${TOK_MARKER}" "${TMP_DIR}/marker-original.jwe"

        # (a) Tampered pin marker: dispatch must not guess a parser.
        cp "${TMP_DIR}/marker-original.jwe" "${TMP_DIR}/marker-pin.jwe"
        rlRun "tamper_jwe_header '${TMP_DIR}/marker-pin.jwe' '.clevis.pin = \"tang\"'" 0 "Tamper the persisted pin marker to tang"
        import_token_jwe "${MARKER_DEVICE}" "${TOK_MARKER}" "${TMP_DIR}/marker-pin.jwe"
        rlRun "cryptsetup luksHeaderBackup '${MARKER_DEVICE}' --header-backup-file '${TMP_DIR}/marker-pin-before.bin'" 0 "Back up LUKS header after the pin tampering"
        unlock_must_fail "${MARKER_DEVICE}" "${MAPPER_PREFIX}-marker" "${TMP_DIR}/marker-pin-unlock.out"
        rlRun "grep -qi 'clevis.tang.url' '${TMP_DIR}/marker-pin-unlock.out'" 0 "The error identifies the missing classical tang configuration"
        assert_header_unchanged "${MARKER_DEVICE}" "${TMP_DIR}/marker-pin-before.bin"

        # Restore the untampered token and prove the volume unlocks
        # again: the rejection was caused by the tampered marker, not
        # by cumulative metadata damage.
        import_token_jwe "${MARKER_DEVICE}" "${TOK_MARKER}" "${TMP_DIR}/marker-original.jwe"
        rlRun "clevis luks unlock -d '${MARKER_DEVICE}' -n '${MAPPER_PREFIX}-marker-restore'" 0 "The restored binding unlocks again"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-marker-restore'" 0 "Close the restored-binding mapper"

        # (b) Tampered kem_kid: key substitution must be detected.
        cp "${TMP_DIR}/marker-original.jwe" "${TMP_DIR}/marker-kid.jwe"
        rlRun "tamper_jwe_header '${TMP_DIR}/marker-kid.jwe' '.kem_kid = (.kem_kid | if startswith(\"A\") then \"B\" + .[1:] else \"A\" + .[1:] end)'" 0 "Tamper the persisted KEM thumbprint"
        import_token_jwe "${MARKER_DEVICE}" "${TOK_MARKER}" "${TMP_DIR}/marker-kid.jwe"
        rlRun "cryptsetup luksHeaderBackup '${MARKER_DEVICE}' --header-backup-file '${TMP_DIR}/marker-kid-before.bin'" 0 "Back up LUKS header after the kem_kid tampering"
        unlock_must_fail "${MARKER_DEVICE}" "${MAPPER_PREFIX}-marker" "${TMP_DIR}/marker-kid-unlock.out"
        rlRun "grep -qi 'kem_kid' '${TMP_DIR}/marker-kid-unlock.out'" 0 "The error identifies the KEM key substitution"
        assert_header_unchanged "${MARKER_DEVICE}" "${TMP_DIR}/marker-kid-before.bin"
        assert_passphrase_still_opens "${MARKER_DEVICE}" "${MAPPER_PREFIX}-marker"

        # (c) Removed epk: a required header parameter must not be
        # guessed or defaulted.
        cp "${TMP_DIR}/marker-original.jwe" "${TMP_DIR}/marker-epk.jwe"
        rlRun "tamper_jwe_header '${TMP_DIR}/marker-epk.jwe' 'del(.epk)'" 0 "Remove the required epk header parameter"
        import_token_jwe "${MARKER_DEVICE}" "${TOK_MARKER}" "${TMP_DIR}/marker-epk.jwe"
        rlRun "cryptsetup luksHeaderBackup '${MARKER_DEVICE}' --header-backup-file '${TMP_DIR}/marker-epk-before.bin'" 0 "Back up LUKS header after the epk removal"
        unlock_must_fail "${MARKER_DEVICE}" "${MAPPER_PREFIX}-marker" "${TMP_DIR}/marker-epk-unlock.out"
        rlRun "grep -qi 'epk' '${TMP_DIR}/marker-epk-unlock.out'" 0 "The error identifies the missing epk parameter"
        assert_header_unchanged "${MARKER_DEVICE}" "${TMP_DIR}/marker-epk-before.bin"
        assert_passphrase_still_opens "${MARKER_DEVICE}" "${MAPPER_PREFIX}-marker"
    rlPhaseEnd

    rlPhaseStartTest "Historical fixture regression"
        if [ ! -d "${FIXTURES_DIR}" ]; then
            rlFail "Frozen fixture directory ${FIXTURES_DIR} does not exist"
        else
            shopt -s nullglob
            fixture_dirs=( "${FIXTURES_DIR}"/*/ )
            shopt -u nullglob
            fixture_count=0
            for fdir in "${fixture_dirs[@]}"; do
                [ -f "${fdir}/metadata.json" ] || continue
                fixture_count=$((fixture_count + 1))
                fname="$(basename "${fdir}")"
                rlLogInfo "Verifying frozen fixture '${fname}': $(jq -c . "${fdir}/metadata.json")"
                if [ ! -f "${fdir}/binding.jwe" ] || [ ! -f "${fdir}/expected.txt" ]; then
                    rlFail "Fixture '${fname}' is incomplete (binding.jwe or expected.txt missing)"
                    continue
                fi
                rlAssertEquals "Fixture '${fname}' expects the fixed tang port" \
                    "http://localhost:${FIXTURE_TANG_PORT}" "$(jq -r '.tang_url // empty' "${fdir}/metadata.json")"

                rm -rf "${TMP_DIR}/fixture-db"
                cp -r "${fdir}/tang-db" "${TMP_DIR}/fixture-db"
                if ! start_tang_http "${TMP_DIR}/fixture-db" "${FIXTURE_TANG_PORT}" "${TMP_DIR}/fixture-tang.log"; then
                    rlFail "Could not start tang for fixture '${fname}' (is port ${FIXTURE_TANG_PORT} occupied?)"
                    continue
                fi
                FIXTURE_TANG_STARTED=1
                if clevis decrypt < "${fdir}/binding.jwe" > "${TMP_DIR}/fixture.out" 2> "${TMP_DIR}/fixture.err"; then
                    rlPass "Fixture '${fname}' decrypts with the current KDF dispatch"
                    rlRun "cmp -s '${fdir}/expected.txt' '${TMP_DIR}/fixture.out'" 0 "Fixture '${fname}' plaintext matches the frozen expectation"
                else
                    rlFail "Fixture '${fname}' does not decrypt: KDF or protocol regression"
                    rlLogInfo "Decrypt error: $(<"${TMP_DIR}/fixture.err")"
                    rlLogInfo "Tang output: $(<"${TMP_DIR}/fixture-tang.log")"
                fi

                rlRun "jose jwe fmt -i- < '${fdir}/binding.jwe' > '${TMP_DIR}/fixture-general.json'" 0 "Convert the fixture binding to general format"
                rlRun "save_jwe_header '${TMP_DIR}/fixture-general.json' '${TMP_DIR}/fixture-hdr.json'" 0 "Decode the fixture binding header"
                rlAssertEquals "Fixture '${fname}' uses the tang-pqc pin" "tang-pqc" "$(jq -r '.clevis.pin' "${TMP_DIR}/fixture-hdr.json")"
                rlAssertEquals "Fixture '${fname}' records the fixture KEM algorithm" \
                    "$(jq -r '.protocol.suite // empty' "${fdir}/metadata.json" | sed 's/^ECMR+//')" \
                    "$(jq -r '.clevis."tang-pqc".alg // empty' "${TMP_DIR}/fixture-hdr.json")"
                stop_tang_http "${FIXTURE_TANG_PORT}"
                FIXTURE_TANG_STARTED=0
            done
            if [ "${fixture_count}" -eq 0 ]; then
                rlFail "No frozen fixtures committed under ${FIXTURES_DIR}: generate one with generate-fixture.sh on a machine with the PQC stack and commit the result (see fixtures/protocol-versions/README.md)"
            else
                rlLogInfo "Verified ${fixture_count} frozen fixture(s)"
            fi
        fi
    rlPhaseEnd

    rlPhaseStartCleanup
        cleanup
        rlLogInfo "Removed temporary LUKS images and stopped the local Tang servers"
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd

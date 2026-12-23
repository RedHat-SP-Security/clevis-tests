#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/hybrid-kdf-version-compat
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
FOREIGN_KEM_ALG="ML-KEM-1024"
KEM_VER="hybrid-v1"
FIXTURE_TANG_PORT=45190

LUKS_PASSPHRASE="pqc-test-passphrase"
TMP_DIR=""
TANG_DB=""
TANG_PORT=""
TANG_URL=""
KEMBROKEN_PORT=""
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

    # The isolated tang of the ECMR-corruption case, when the test
    # dies inside that case.
    if [[ -n "${AEADBROKEN_PORT:-}" ]]; then
        stop_tang_http "${AEADBROKEN_PORT}" 2>/dev/null || :
        AEADBROKEN_PORT=""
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
    # rlRun evaluates its string as a shell command, so the paths are
    # %q-quoted: a TMPDIR value containing shell syntax must never be
    # able to close the quoting and change the command's meaning.
    local img_q pass_q
    img_q="$(printf '%q' "$1")"
    pass_q="$(printf '%q' "${TMP_DIR}/luks.pass")"
    rlRun "dd if=/dev/zero of=${img_q} bs=1M count=64 status=none" 0 "Create temporary LUKS2 image"
    rlRun "cryptsetup luksFormat --type luks2 --batch-mode --key-file ${pass_q} ${img_q}" 0 "Format temporary LUKS2 image"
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
    rlLogInfo "Failed unlock output: $(<"${out}")"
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
        # Distinct prerequisite classes: the distro tools are declared
        # in the test's require list, so a missing one is environment
        # breakage and fails the run. The PQC stack (the tang-pqc pin
        # ships inside the PQC-enabled clevis build, jose with
        # ML-KEM-768, hybrid-capable tang) is only expected on PQC
        # runs: ordinary runs skip the test cleanly, while the PQC
        # plans set PQC_HYBRID_REQUIRED=1 to make a missing stack a
        # failure -- hybrid coverage is the point of those runs.
        for command in jose curl jq python3 cryptsetup socat fuser; do
            if ! command -v "${command}" >/dev/null 2>&1; then
                rlDie "Required test command '${command}' is missing; it is declared in the test's require list"
            fi
        done
        pqc_skip_or_die() { # MESSAGE
            if [ "${PQC_HYBRID_REQUIRED:-0}" = "1" ]; then
                rlDie "$1"
            fi
            rlLogInfo "SKIP: $1"
            rlLogInfo "Set PQC_HYBRID_REQUIRED=1 (the PQC plans do) to make missing hybrid prerequisites a failure"
            rlPhaseEnd
            rlJournalPrintText
            rlJournalEnd
            exit 0
        }
        for command in clevis clevis-luks-bind clevis-luks-pass clevis-encrypt-tang-pqc clevis-decrypt; do
            if ! command -v "${command}" >/dev/null 2>&1; then
                pqc_skip_or_die "Required T4.2 command '${command}' is missing: the full PQC stack is not installed on this host"
            fi
        done
        for package in clevis clevis-luks clevis-pin-tang-pqc tang jose; do
            rlLogInfo "$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE} built %{BUILDTIME:date}\n' "${package}" 2>&1)"
        done

        FIXTURES_DIR="$(pwd)/fixtures/protocol-versions"
        # The fixture paths -- including the pwd-derived prefix -- reach
        # rlRun command strings in the fixture phase below; refuse
        # anything outside a plain character set, same as TMP_DIR above,
        # so a crafted path can never change the meaning of those
        # commands.
        [[ "${FIXTURES_DIR}" =~ ^[A-Za-z0-9/._-]+$ ]] \
            || rlDie "Fixture directory path is not shell-safe: ${FIXTURES_DIR}"
        rlLogInfo "Frozen fixture directory: ${FIXTURES_DIR}"

        TMP_DIR="$(mktemp -d)" || rlDie "Could not create temporary directory"
        # The rlRun strings below interpolate ${TMP_DIR}-derived paths;
        # refuse a TMPDIR whose expansion contains shell metacharacters,
        # so the paths can never change the meaning of those commands.
        [[ "${TMP_DIR}" =~ ^[A-Za-z0-9/._-]+$ ]] \
            || rlDie "TMPDIR-derived path is not shell-safe: ${TMP_DIR}"
        TANG_DB="${TMP_DIR}/tang/db"
        rlRun "mkdir -p '${TANG_DB}'" 0 "Create temporary Tang key database"
        printf '%s\n' "${LUKS_PASSPHRASE}" > "${TMP_DIR}/luks.pass"

        gen_tang_keys --require-kem "${TANG_DB}" \
            || pqc_skip_or_die "The installed jose does not provide ML-KEM-768: the full PQC stack is not available on this host"

        start_tang_http "${TANG_DB}" "" "${TMP_DIR}/tang.log" || rlDie "Temporary Tang server did not start"
        TANG_PORT="${TANG_HTTP_PORT}"
        TANG_URL="http://localhost:${TANG_PORT}"

        VERSION="$(curl -fsS --connect-timeout 5 --max-time 10 "${TANG_URL}/version")" \
            || pqc_skip_or_die "Local Tang /version endpoint is unavailable: the full PQC stack is not available on this host"
        if [[ "$(jq -r '.features.hybrid_recovery // false' <<< "${VERSION}")" != "true" ]]; then
            pqc_skip_or_die "Local Tang does not report hybrid recovery support"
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
            # The assertions are deliberately strict: the merged client
            # validates the response protected header BEFORE decrypting
            # the transport JWE (fail closed, so an untrusted version is
            # reported as a version error rather than surfacing as an
            # authentication failure). A client that skipped the kem_ver
            # check, or rejected the tampering at the tag instead, fails
            # these greps and with them the phase -- a dispatch-order
            # regression must be re-examined, not silently accepted.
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

        # clevis installs no libcryptsetup token handler, so
        # `cryptsetup open --token-id' cannot process clevis tokens;
        # the supported per-slot recovery path is `clevis luks pass',
        # which decrypts one slot's binding into the passphrase that
        # activates the volume.
        SLOT_CLASSICAL="$(grep -E '^[[:space:]]*[0-9]+:[[:space:]]+tang([[:space:]]|$)' "${TMP_DIR}/mixed-list.txt" | head -1 | sed 's/^[[:space:]]*\([0-9]*\):.*/\1/')"
        SLOT_HYBRID="$(grep -E '^[[:space:]]*[0-9]+:[[:space:]]+tang-pqc([[:space:]]|$)' "${TMP_DIR}/mixed-list.txt" | head -1 | sed 's/^[[:space:]]*\([0-9]*\):.*/\1/')"
        rlAssertNotEquals "The two bindings use separate slots" "${SLOT_CLASSICAL}" "${SLOT_HYBRID}"

        rlRun "clevis luks pass -d '${MIX_DEVICE}' -s '${SLOT_CLASSICAL}' > '${TMP_DIR}/mixed-ec.key'" 0 "Recover the classical slot passphrase on its own"
        rlRun "cryptsetup open --key-file '${TMP_DIR}/mixed-ec.key' '${MIX_DEVICE}' '${MAPPER_PREFIX}-mixed-ec'" 0 "The classical slot unlocks on its own"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-mixed-ec'" 0 "Close the classical mapper"
        rlRun "clevis luks pass -d '${MIX_DEVICE}' -s '${SLOT_HYBRID}' > '${TMP_DIR}/mixed-kem.key'" 0 "Recover the hybrid slot passphrase on its own"
        rlRun "cryptsetup open --key-file '${TMP_DIR}/mixed-kem.key' '${MIX_DEVICE}' '${MAPPER_PREFIX}-mixed-kem'" 0 "The hybrid slot unlocks on its own"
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

        # (b) Corrupted server key material is rejected loudly, never a
        # silent wrong key. The SERVER's ECMR private scalar is
        # corrupted while its public key - and therefore the
        # advertisement and kid - stay intact. Note that this case
        # deliberately does NOT try to make the client derive a wrong
        # content key from a usable recovery: that is impossible by
        # design. Corrupting the KEM seed makes tang's ek_digest
        # anti-oracle check reject /rec-kem (HTTP 400); corrupting the
        # ECMR scalar makes tang's key-match validation reject /rec
        # (HTTP 403, verified below) -- the hardened server never
        # returns a response that would lead to a wrong content key.
        # Tampering the binding instead (as an earlier revision did)
        # changes the AAD and fails at the tag before any derivation,
        # and a JWE with a valid tag over a tampered header cannot be
        # constructed outside the pin. The remaining scenario -- a
        # client-side KDF bug deriving a wrong key from correct
        # responses -- is exactly what the frozen-fixture regression
        # phase catches on every build.
        AEADBROKEN_DB="${TMP_DIR}/tang-ecmr-broken/db"
        rlRun "mkdir -p '${AEADBROKEN_DB}'" 0 "Create the isolated Tang db for the ECMR corruption"
        gen_tang_keys --require-kem "${AEADBROKEN_DB}" \
            || rlFail "The isolated ECMR-corruption db requires ML-KEM-768 support"
        start_tang_http "${AEADBROKEN_DB}" "" "${TMP_DIR}/tang-ecmr-broken.log" \
            || rlFail "Isolated Tang server for the ECMR corruption did not start"
        AEADBROKEN_PORT="${TANG_HTTP_PORT}"
        AEADBROKEN_CONFIG="$(printf '{"url":"http://localhost:%s","alg":"%s"}' "${AEADBROKEN_PORT}" "${KEM_ALG}")"
        printf '%s' "corrupted server key plaintext" > "${TMP_DIR}/ct-plain"
        rlRun "clevis encrypt tang-pqc '${AEADBROKEN_CONFIG}' -y < '${TMP_DIR}/ct-plain' > '${TMP_DIR}/ct.jwe'" 0 "Bind against the isolated server before the corruption"
        rlRun "clevis decrypt < '${TMP_DIR}/ct.jwe' > '${TMP_DIR}/ct-plain.out'" 0 "Control: the binding decrypts before the corruption"
        rlRun "cmp -s '${TMP_DIR}/ct-plain' '${TMP_DIR}/ct-plain.out'" 0 "Control plaintext matches"

        stop_tang_http "${AEADBROKEN_PORT}"
        # jose loads the ECMR private scalar from 'd' and never
        # cross-checks it against the public 'x'/'y' members, so
        # flipping a scalar byte keeps the advertisement (pub, kid)
        # valid while the ECDH recovery derives from a different
        # scalar.
        rlRun "jq '(.d | startswith(\"A\")) as \$a | .d = (if \$a then \"B\" + .d[1:] else \"A\" + .d[1:] end)' \
            '${AEADBROKEN_DB}/exc.jwk' > '${AEADBROKEN_DB}/exc.jwk.new'" 0 "Corrupt the ECMR private scalar, keeping the public key"
        mv "${AEADBROKEN_DB}/exc.jwk.new" "${AEADBROKEN_DB}/exc.jwk"
        start_tang_http "${AEADBROKEN_DB}" "${AEADBROKEN_PORT}" "${TMP_DIR}/tang-ecmr-broken.log" \
            || rlFail "Isolated Tang server did not restart with the corrupted ECMR key"
        if clevis decrypt < "${TMP_DIR}/ct.jwe" > "${TMP_DIR}/ct.out" 2> "${TMP_DIR}/ct.err"; then
            rlFail "Decrypt succeeded although the server key material was corrupted"
        else
            # The trailing slash pins the match to the /rec endpoint:
            # a /rec-kem failure must not satisfy the ECMR-rejection
            # assertion.
            rlRun "grep -Eq 'HTTP 403|/rec/' '${TMP_DIR}/ct.err'" 0 "The server rejected the key-mismatch recovery with an identifiable error"
            rlLogInfo "Expected decrypt error: $(<"${TMP_DIR}/ct.err")"
            rlAssertEquals "No plaintext was emitted from the corrupted binding" "0" "$(wc -c < "${TMP_DIR}/ct.out")"
        fi
        stop_tang_http "${AEADBROKEN_PORT}"
        AEADBROKEN_PORT=""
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
        # The tampered thumbprint makes the client fetch /adv-kem with
        # an unknown kid (HTTP error) or fetch an advertisement that
        # lacks the tampered key (substitution error): both identify
        # the KEM key, neither is a silent wrong key.
        rlRun "grep -Eqi 'adv-kem|key substitution' '${TMP_DIR}/marker-kid-unlock.out'" 0 "The error identifies the tampered KEM key"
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
        # The fixture port is fixed by design: the frozen binding bakes
        # http://localhost:45190 into its protected header, which is the
        # JWE AAD, so neither the URL nor the port can ever be rewritten
        # and a per-invocation port is not possible. Collisions are
        # serialized instead: generate-fixture.sh holds the same lock
        # for its whole run, and a port that is busy while the lock is
        # held is reported as port contention, separately from any
        # fixture decryption failure.
        fixture_contention=0
        # The lock path is deliberately fixed (never TMPDIR-derived) and
        # shared with generate-fixture.sh, so a generator and a test
        # running under different TMPDIR values still serialize on the
        # same shared port. The open is hardened like the generator's:
        # an existing non-regular path is refused up front, the O_RDWR
        # open cannot block on a FIFO swapped in behind the check, and
        # the opened descriptor must resolve to exactly the lock path,
        # so a swapped symlink is refused too.
        FIXTURE_LOCK="/tmp/clevis-fixture-${FIXTURE_TANG_PORT}.lock"
        if [ -e "${FIXTURE_LOCK}" ] && [ ! -f "${FIXTURE_LOCK}" ]; then
            rlFail "Fixture lock path ${FIXTURE_LOCK} exists and is not a regular file; refusing to touch it"
            fixture_contention=1
        else
            exec 8<>"${FIXTURE_LOCK}" || { rlFail "Could not open the fixture port lock ${FIXTURE_LOCK}"; fixture_contention=1; }
        fi
        if [ "${fixture_contention}" != "1" ]; then
            if [ ! -f /proc/self/fd/8 ] \
               || [ "$(readlink -f /proc/self/fd/8)" != "${FIXTURE_LOCK}" ]; then
                rlFail "Fixture lock descriptor does not resolve to ${FIXTURE_LOCK}; refusing a swapped lock path"
                fixture_contention=1
            elif ! flock -w 300 8; then
                rlFail "Could not acquire the fixture port lock ${FIXTURE_LOCK} within 300s"
                fixture_contention=1
            elif ss -tln 2>/dev/null | grep -q ":${FIXTURE_TANG_PORT} "; then
                rlFail "Port ${FIXTURE_TANG_PORT} is occupied while the fixture lock is held: report as port contention, not as a fixture or KDF failure"
                fixture_contention=1
            fi
        fi
        if [ "${fixture_contention}" = "1" ]; then
            rlLogInfo "Skipping the fixture decryption because of port contention"
        elif [ ! -d "${FIXTURES_DIR}" ]; then
            rlFail "Frozen fixture directory ${FIXTURES_DIR} does not exist"
        else
            shopt -s nullglob
            fixture_dirs=( "${FIXTURES_DIR}"/*/ )
            shopt -u nullglob
            fixture_count=0
            for fdir in "${fixture_dirs[@]}"; do
                fname="$(basename "${fdir}")"
                fixture_count=$((fixture_count + 1))
                # The fixture name is contributor-controlled and reaches
                # rlRun command strings below; refuse anything outside a
                # plain character set so a crafted name can never change
                # the meaning of those commands.
                case "${fname}" in
                    *[!A-Za-z0-9._-]*)
                        rlFail "Fixture directory name '${fname}' contains characters outside [A-Za-z0-9._-]: refusing to process it"
                        continue
                        ;;
                esac
                if [ ! -f "${fdir}/metadata.json" ]; then
                    rlFail "Fixture '${fname}' is missing metadata.json: not a recognizable frozen fixture (see fixtures/protocol-versions/README.md)"
                    continue
                fi
                rlLogInfo "Verifying frozen fixture '${fname}': $(jq -c . "${fdir}/metadata.json")"
                if [ ! -f "${fdir}/binding.jwe" ] || [ ! -f "${fdir}/expected.txt" ] || [ ! -d "${fdir}/tang-db" ]; then
                    rlFail "Fixture '${fname}' is incomplete (binding.jwe, expected.txt or tang-db missing)"
                    continue
                fi
                rlAssertEquals "Fixture '${fname}' expects the fixed tang port" \
                    "http://localhost:${FIXTURE_TANG_PORT}" "$(jq -r '.tang_url // empty' "${fdir}/metadata.json")"

                # The client reads the tang URL from the binding header,
                # so validate it against the metadata BEFORE decryption:
                # a binding that points elsewhere would make the test
                # guest contact an arbitrary host. Never decrypt such a
                # fixture. Both the pin and the URL are hard gates: a
                # binding whose pin selects a different parser (e.g.
                # 'tang' with an external clevis.tang.url) must fail
                # here, not merely log an assertion and decrypt anyway.
                rlRun "jose jwe fmt -i- < '${fdir}/binding.jwe' > '${TMP_DIR}/fixture-general.json'" 0 "Convert the fixture binding to general format"
                rlRun "save_jwe_header '${TMP_DIR}/fixture-general.json' '${TMP_DIR}/fixture-hdr.json'" 0 "Decode the fixture binding header"
                if [ "$(jq -r '.clevis.pin // empty' "${TMP_DIR}/fixture-hdr.json")" != "tang-pqc" ]; then
                    rlFail "Fixture '${fname}' does not use the tang-pqc pin: refusing to decrypt"
                    continue
                fi
                fixture_url="$(jq -r '.clevis."tang-pqc".url // empty' "${TMP_DIR}/fixture-hdr.json")"
                if [ -z "${fixture_url}" ] || [ "${fixture_url}" != "http://localhost:${FIXTURE_TANG_PORT}" ]; then
                    rlFail "Fixture '${fname}' binding points at '${fixture_url}' instead of the fixed local tang URL: refusing to decrypt"
                    continue
                fi
                rlAssertEquals "Fixture '${fname}' records the fixture KEM algorithm" \
                    "$(jq -r '.protocol.suite // empty' "${fdir}/metadata.json" | sed 's/^ECMR+//')" \
                    "$(jq -r '.clevis."tang-pqc".alg // empty' "${TMP_DIR}/fixture-hdr.json")"

                rm -rf "${TMP_DIR}/fixture-db"
                cp -r "${fdir}/tang-db" "${TMP_DIR}/fixture-db"
                # 8>&- keeps the fixture lock out of the tangd/socat
                # child: an orphaned listener must not hold the lock
                # after the test exits. The started-flag is set BEFORE
                # the call so an interruption between the listener
                # starting and the bookkeeping completing still leaves
                # cleanup able to stop it by port.
                FIXTURE_TANG_STARTED=1
                if ! start_tang_http "${TMP_DIR}/fixture-db" "${FIXTURE_TANG_PORT}" "${TMP_DIR}/fixture-tang.log" 8>&-; then
                    FIXTURE_TANG_STARTED=0
                    rlFail "Could not start tang for fixture '${fname}' on port ${FIXTURE_TANG_PORT}: the port is baked into the frozen binding and cannot be changed, so free it and re-run"
                    continue
                fi
                if clevis decrypt < "${fdir}/binding.jwe" > "${TMP_DIR}/fixture.out" 2> "${TMP_DIR}/fixture.err"; then
                    rlPass "Fixture '${fname}' decrypts with the current KDF dispatch"
                    rlRun "cmp -s '${fdir}/expected.txt' '${TMP_DIR}/fixture.out'" 0 "Fixture '${fname}' plaintext matches the frozen expectation"
                else
                    rlFail "Fixture '${fname}' does not decrypt: KDF or protocol regression"
                    rlLogInfo "Decrypt error: $(<"${TMP_DIR}/fixture.err")"
                    rlLogInfo "Tang output: $(<"${TMP_DIR}/fixture-tang.log")"
                fi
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

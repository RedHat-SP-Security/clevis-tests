#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/hybrid-sss-recovery
#   Description: T3.4 hybrid key recovery through SSS policies and
#                legacy stored-advertisement binding migration. SSS is
#                where protocol mixing happens implicitly: a single
#                policy can combine classical tang children with hybrid
#                tang-pqc children, so each child must be explicitly
#                typed and must never silently degrade to another
#                recovery path.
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
# Passphrase shared by all temporary LUKS2 images; written to a key
# file once so luksFormat and "clevis luks bind -k" always use
# identical key bytes.
LUKS_PASSPHRASE="pqc-test-passphrase"
TMP_DIR=""
TANG_DB_A=""
TANG_DB_B=""
PORT_A=""
PORT_B=""
MAPPER_PREFIX="clevis-t3-4-$$"
CLEANUP_DONE=0

cleanup() {
    local exit_status=$?
    [[ "${CLEANUP_DONE}" == "1" ]] && return "${exit_status}"
    CLEANUP_DONE=1

    for mapper in legacy regen; do
        mapper="${MAPPER_PREFIX}-${mapper}"
        cryptsetup close "${mapper}" 2>/dev/null || :
    done

    if [[ -n "${PORT_A}" ]]; then
        stop_tang_http "${PORT_A}" 2>/dev/null || :
        PORT_A=""
    fi
    if [[ -n "${PORT_B}" ]]; then
        stop_tang_http "${PORT_B}" 2>/dev/null || :
        PORT_B=""
    fi

    stop_tang_fault_proxy 2>/dev/null || :

    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
        TMP_DIR=""
    fi
    return "${exit_status}"
}
trap cleanup EXIT

# Decode the protected header of the compact child JWE string $1 (an
# element of the parent's clevis.sss.jwe array) to stdout.
child_header() { # CHILD_JWE
    cut -d. -f1 <<< "$1" | jose b64 dec -i-
}

rlJournalStart
    rlPhaseStartSetup
        rlRun ". ../../TestHelpers/utils.sh" 0 "Load shared Tang helpers"
        for command in clevis clevis-luks-bind clevis-luks-regen clevis-encrypt-sss clevis-decrypt-sss clevis-encrypt-tang-pqc clevis-decrypt jose curl jq python3 cryptsetup socat fuser; do
            if ! command -v "${command}" >/dev/null 2>&1; then
                rlDie "Required T3.4 command '${command}' is missing; install the production Clevis PQC package and test dependencies"
            fi
        done
        for package in clevis clevis-luks clevis-pin-tang-pqc tang jose; do
            rlLogInfo "$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE} built %{BUILDTIME:date}\n' "${package}" 2>&1)"
        done

        TMP_DIR="$(mktemp -d)" || rlDie "Could not create temporary directory"
        TANG_DB_A="${TMP_DIR}/tang-a/db"
        TANG_DB_B="${TMP_DIR}/tang-b/db"
        rlRun "mkdir -p '${TANG_DB_A}' '${TANG_DB_B}'" 0 "Create temporary Tang key databases"
        printf '%s\n' "${LUKS_PASSPHRASE}" > "${TMP_DIR}/luks.pass"

        gen_tang_keys --require-kem "${TANG_DB_A}" || rlDie "T3.4 requires a jose build with ML-KEM-768 support"
        gen_tang_keys --require-kem "${TANG_DB_B}" || rlDie "T3.4 requires a jose build with ML-KEM-768 support"

        start_tang_http "${TANG_DB_A}" "" "${TMP_DIR}/tang-a.log" || rlDie "Tang server A did not start"
        PORT_A="${TANG_HTTP_PORT}"
        start_tang_http "${TANG_DB_B}" "" "${TMP_DIR}/tang-b.log" || rlDie "Tang server B did not start"
        PORT_B="${TANG_HTTP_PORT}"
        rlAssertNotEquals "The two Tang servers use distinct ports" "${PORT_A}" "${PORT_B}"
        TANG_URL_A="http://localhost:${PORT_A}"
        TANG_URL_B="http://localhost:${PORT_B}"

        for url in "${TANG_URL_A}" "${TANG_URL_B}"; do
            VERSION="$(curl -fsS "${url}/version")" || rlDie "Tang /version endpoint is unavailable at ${url}"
            if [[ "$(jq -r '.features.hybrid_recovery // false' <<< "${VERSION}")" != "true" ]]; then
                rlDie "Tang at ${url} does not report hybrid recovery support"
            fi
        done

        # Pin each child to its server's signing key so no trust prompt
        # appears: the pinned thumbprint also persists into the binding,
        # which clevis luks regen reuses at rebind time.
        THP_A="$(jose jwk thp -i "${TANG_DB_A}/sig.jwk")"
        THP_B="$(jose jwk thp -i "${TANG_DB_B}/sig.jwk")"

        start_tang_fault_proxy "${TANG_URL_B}" || rlDie "Tang fault proxy did not start"
        rlLogInfo "Started Tang A at ${TANG_URL_A}, Tang B at ${TANG_URL_B} and the fault proxy at ${TANG_PROXY_URL}"

        SSS_PQC_T1="$(jq -nc --arg urla "${TANG_URL_A}" --arg thpa "${THP_A}" --arg urlb "${TANG_URL_B}" --arg thpb "${THP_B}" '{t:1, pins:{"tang-pqc":[{url:$urla, thp:$thpa}, {url:$urlb, thp:$thpb}]}}')"
        SSS_PQC_T2="$(jq -nc --arg urla "${TANG_URL_A}" --arg thpa "${THP_A}" --arg urlb "${TANG_URL_B}" --arg thpb "${THP_B}" '{t:2, pins:{"tang-pqc":[{url:$urla, thp:$thpa}, {url:$urlb, thp:$thpb}]}}')"
        SSS_MIXED_T1="$(jq -nc --arg urla "${TANG_URL_A}" --arg thpa "${THP_A}" --arg urlp "${TANG_PROXY_URL}" --arg thpb "${THP_B}" --arg alg "${KEM_ALG}" '{t:1, pins:{tang:[{url:$urla, thp:$thpa}], "tang-pqc":[{url:$urlp, thp:$thpb, alg:$alg}]}}')"
        LEGACY_HYBRID_CFG="$(jq -nc --arg urlp "${TANG_PROXY_URL}" --arg thpb "${THP_B}" --arg alg "${KEM_ALG}" '{url:$urlp, thp:$thpb, alg:$alg}')"
    rlPhaseEnd

    rlPhaseStartTest "SSS with two PQC tangs recovers at the threshold"
        printf '%s' "sss threshold plaintext" > "${TMP_DIR}/sss-plain"

        rlRun "clevis encrypt sss '${SSS_PQC_T1}' < '${TMP_DIR}/sss-plain' > '${TMP_DIR}/sss-t1.jwe'" 0 "Encrypt with a t=1 SSS policy of two tang-pqc children"
        rlRun "clevis decrypt < '${TMP_DIR}/sss-t1.jwe' > '${TMP_DIR}/sss-t1.out'" 0 "The t=1 policy decrypts with both servers up"
        rlRun "cmp -s '${TMP_DIR}/sss-plain' '${TMP_DIR}/sss-t1.out'" 0 "t=1 round-trip plaintext matches"

        rlRun "jose jwe fmt -i- < '${TMP_DIR}/sss-t1.jwe' > '${TMP_DIR}/sss-t1-general.json'" 0 "Convert the SSS binding to general format"
        rlRun "save_jwe_header '${TMP_DIR}/sss-t1-general.json' '${TMP_DIR}/sss-t1-hdr.json'" 0 "Decode the SSS binding header"
        rlAssertEquals "The parent JWE selects the sss pin" "sss" "$(jq -r '.clevis.pin' "${TMP_DIR}/sss-t1-hdr.json")"
        rlAssertEquals "The threshold is recorded in the policy" "1" "$(jq -r '.clevis.sss.t' "${TMP_DIR}/sss-t1-hdr.json")"

        hybrid_children=0
        while read -r child_jwe; do
            chdr="$(child_header "${child_jwe}")"
            rlAssertEquals "Every key share is explicitly typed as tang-pqc" "tang-pqc" "$(jq -r '.clevis.pin // empty' <<< "${chdr}")"
            rlAssertEquals "Every key share records the hybrid KEM algorithm" "${KEM_ALG}" "$(jq -r '.clevis."tang-pqc".alg // empty' <<< "${chdr}")"
            rlAssertEquals "Every key share carries ECMR and KEM thumbprints" "true" "$(jq -r '.kid and .kem_kid' <<< "${chdr}")"
            hybrid_children=$((hybrid_children + 1))
        done < <(jq -r '.clevis.sss.jwe[]' "${TMP_DIR}/sss-t1-hdr.json")
        rlAssertEquals "Both key shares are hybrid children" "2" "${hybrid_children}"

        # Threshold t=1: either server alone satisfies the policy.
        stop_tang_http "${PORT_B}"
        if clevis decrypt < "${TMP_DIR}/sss-t1.jwe" > "${TMP_DIR}/sss-t1.out" 2> "${TMP_DIR}/sss-t1.err"; then
            rlPass "The t=1 policy decrypts with server B down"
            rlRun "cmp -s '${TMP_DIR}/sss-plain' '${TMP_DIR}/sss-t1.out'" 0 "Outage recovery plaintext matches (server B down)"
        else
            rlFail "The t=1 policy did not decrypt with server B down"
            rlLogInfo "Decrypt error: $(<"${TMP_DIR}/sss-t1.err")"
        fi
        start_tang_http "${TANG_DB_B}" "${PORT_B}" "${TMP_DIR}/tang-b.log" || rlDie "Tang server B did not restart on port ${PORT_B}"

        stop_tang_http "${PORT_A}"
        if clevis decrypt < "${TMP_DIR}/sss-t1.jwe" > "${TMP_DIR}/sss-t1.out" 2> "${TMP_DIR}/sss-t1.err"; then
            rlPass "The t=1 policy decrypts with server A down"
            rlRun "cmp -s '${TMP_DIR}/sss-plain' '${TMP_DIR}/sss-t1.out'" 0 "Outage recovery plaintext matches (server A down)"
        else
            rlFail "The t=1 policy did not decrypt with server A down"
            rlLogInfo "Decrypt error: $(<"${TMP_DIR}/sss-t1.err")"
        fi
        start_tang_http "${TANG_DB_A}" "${PORT_A}" "${TMP_DIR}/tang-a.log" || rlDie "Tang server A did not restart on port ${PORT_A}"

        # Threshold t=2: both servers are required.
        rlRun "clevis encrypt sss '${SSS_PQC_T2}' < '${TMP_DIR}/sss-plain' > '${TMP_DIR}/sss-t2.jwe'" 0 "Encrypt with a t=2 SSS policy of two tang-pqc children"
        rlRun "clevis decrypt < '${TMP_DIR}/sss-t2.jwe' > '${TMP_DIR}/sss-t2.out'" 0 "The t=2 policy decrypts with both servers up"
        rlRun "cmp -s '${TMP_DIR}/sss-plain' '${TMP_DIR}/sss-t2.out'" 0 "t=2 round-trip plaintext matches"

        stop_tang_http "${PORT_B}"
        if clevis decrypt < "${TMP_DIR}/sss-t2.jwe" > "${TMP_DIR}/sss-t2.out" 2> "${TMP_DIR}/sss-t2.err"; then
            rlFail "The t=2 policy decrypted with a required server down"
        else
            rlPass "The t=2 policy fails when a required server is down"
            rlLogInfo "Expected decrypt error: $(<"${TMP_DIR}/sss-t2.err")"
        fi
        start_tang_http "${TANG_DB_B}" "${PORT_B}" "${TMP_DIR}/tang-b.log" || rlDie "Tang server B did not restart on port ${PORT_B}"
        rlRun "clevis decrypt < '${TMP_DIR}/sss-t2.jwe' > '${TMP_DIR}/sss-t2.out'" 0 "The t=2 policy decrypts again with both servers up"
    rlPhaseEnd

    rlPhaseStartTest "Mixed SSS children are explicitly typed and never degrade"
        printf '%s' "mixed sss plaintext" > "${TMP_DIR}/mixed-plain"
        rlRun "clevis encrypt sss '${SSS_MIXED_T1}' < '${TMP_DIR}/mixed-plain' > '${TMP_DIR}/mixed.jwe'" 0 "Encrypt with a mixed tang + tang-pqc SSS policy"
        rlRun "clevis decrypt < '${TMP_DIR}/mixed.jwe' > '${TMP_DIR}/mixed.out'" 0 "The mixed policy decrypts with both servers up"
        rlRun "cmp -s '${TMP_DIR}/mixed-plain' '${TMP_DIR}/mixed.out'" 0 "Mixed round-trip plaintext matches"

        rlRun "jose jwe fmt -i- < '${TMP_DIR}/mixed.jwe' > '${TMP_DIR}/mixed-general.json'" 0 "Convert the mixed SSS binding to general format"
        rlRun "save_jwe_header '${TMP_DIR}/mixed-general.json' '${TMP_DIR}/mixed-hdr.json'" 0 "Decode the mixed SSS binding header"
        rlAssertEquals "The mixed parent JWE selects the sss pin" "sss" "$(jq -r '.clevis.pin' "${TMP_DIR}/mixed-hdr.json")"

        classical_child=""
        hybrid_child=""
        child_count=0
        while read -r child_jwe; do
            child_count=$((child_count + 1))
            chdr="$(child_header "${child_jwe}")"
            case "$(jq -r '.clevis.pin // empty' <<< "${chdr}")" in
                tang) classical_child="${chdr}" ;;
                tang-pqc) hybrid_child="${chdr}" ;;
                *) rlFail "SSS child carries an unexpected pin: ${chdr}" ;;
            esac
        done < <(jq -r '.clevis.sss.jwe[]' "${TMP_DIR}/mixed-hdr.json")
        rlAssertEquals "The mixed policy holds two key shares" "2" "${child_count}"
        if [ -n "${classical_child}" ]; then
            rlAssertEquals "The classical child is explicitly typed" "tang" "$(jq -r '.clevis.pin' <<< "${classical_child}")"
            rlAssertEquals "The classical child carries no KEM material" "false" "$(jq -r 'has("kem_kid")' <<< "${classical_child}")"
        else
            rlFail "No classical tang child found in the mixed policy"
        fi
        if [ -n "${hybrid_child}" ]; then
            rlAssertEquals "The hybrid child is explicitly typed" "tang-pqc" "$(jq -r '.clevis.pin' <<< "${hybrid_child}")"
            rlAssertEquals "The hybrid child records the KEM algorithm" "${KEM_ALG}" "$(jq -r '.clevis."tang-pqc".alg // empty' <<< "${hybrid_child}")"
            rlAssertEquals "The hybrid child carries ECMR and KEM thumbprints" "true" "$(jq -r '.kid and .kem_kid' <<< "${hybrid_child}")"
        else
            rlFail "No hybrid tang-pqc child found in the mixed policy"
        fi

        # When only the hybrid child can satisfy the policy, recovery
        # must go through its KEM channel -- visible as a /rec-kem POST
        # through the fault proxy.
        stop_tang_http "${PORT_A}"
        : > "${TANG_PROXY_EVENTS}"
        rlRun "clevis decrypt < '${TMP_DIR}/mixed.jwe' > '${TMP_DIR}/mixed.out'" 0 "The mixed policy decrypts via the hybrid child alone"
        rlRun "cmp -s '${TMP_DIR}/mixed-plain' '${TMP_DIR}/mixed.out'" 0 "Hybrid-only recovery plaintext matches"
        rlRun "grep -Eq '(^|[[:space:]])POST /rec-kem/' '${TANG_PROXY_EVENTS}'" 0 "The hybrid child used its KEM recovery path"

        # No silent degradation: with the classical server down and the
        # KEM channel blocked, the hybrid child must fail -- never fall
        # back to classical ECDH-ES to satisfy the policy.
        printf 'block-rec-kem\n' > "${TANG_PROXY_MODE_FILE}"
        : > "${TANG_PROXY_EVENTS}"
        if clevis decrypt < "${TMP_DIR}/mixed.jwe" > "${TMP_DIR}/mixed-degraded.out" 2> "${TMP_DIR}/mixed-degraded.err"; then
            rlFail "The mixed policy silently degraded the hybrid child to classical recovery"
        else
            rlPass "The mixed policy fails instead of degrading the hybrid child"
            rlLogInfo "Expected decrypt error: $(<"${TMP_DIR}/mixed-degraded.err")"
        fi
        rlRun "grep -Eq '(^|[[:space:]])POST /rec-kem/' '${TANG_PROXY_EVENTS}'" 0 "The blocked KEM recovery was attempted"

        printf 'passthrough\n' > "${TANG_PROXY_MODE_FILE}"
        rlRun "clevis decrypt < '${TMP_DIR}/mixed.jwe' > '${TMP_DIR}/mixed.out'" 0 "Control: the mixed policy decrypts again after the block is lifted"
        start_tang_http "${TANG_DB_A}" "${PORT_A}" "${TMP_DIR}/tang-a.log" || rlDie "Tang server A did not restart on port ${PORT_A}"
    rlPhaseEnd

    rlPhaseStartTest "Legacy stored-advertisement hybrid binding migrates via regen"
        MIG_DEVICE="${TMP_DIR}/migration-luks.img"
        rlRun "dd if=/dev/zero of='${MIG_DEVICE}' bs=1M count=64 status=none" 0 "Create temporary LUKS2 image"
        rlRun "cryptsetup luksFormat --type luks2 --batch-mode --key-file '${TMP_DIR}/luks.pass' '${MIG_DEVICE}'" 0 "Format temporary LUKS2 image"

        # A pre-tang_pub server still supports hybrid recovery but makes
        # clevis store the whole advertisement in the JWE header -- the
        # legacy binding format.
        printf 'no-tang-pub\n' > "${TANG_PROXY_MODE_FILE}"
        rlRun "clevis luks bind -y -f -k '${TMP_DIR}/luks.pass' -d '${MIG_DEVICE}' tang-pqc '${LEGACY_HYBRID_CFG}'" 0 "Provision a legacy stored-advertisement hybrid binding"
        rlRun "save_clevis_jwe '${MIG_DEVICE}' '${TMP_DIR}/legacy-binding.jwe'" 0 "Extract the legacy binding JWE"
        rlRun "save_jwe_header '${TMP_DIR}/legacy-binding.jwe' '${TMP_DIR}/legacy-hdr.json'" 0 "Decode the legacy binding header"
        rlRun "jq -e '.clevis.\"tang-pqc\".adv != null' '${TMP_DIR}/legacy-hdr.json'" 0 "The legacy binding stores the advertisement"
        rlAssertEquals "The legacy binding is still hybrid" "${KEM_ALG}" "$(jq -r '.clevis."tang-pqc".alg // empty' "${TMP_DIR}/legacy-hdr.json")"
        rlAssertEquals "The legacy binding carries ECMR and KEM thumbprints" "true" "$(jq -r '.kid and .kem_kid' "${TMP_DIR}/legacy-hdr.json")"
        LEGACY_KID="$(jq -r '.kid // empty' "${TMP_DIR}/legacy-hdr.json")"
        LEGACY_KEM_KID="$(jq -r '.kem_kid // empty' "${TMP_DIR}/legacy-hdr.json")"

        # The stored advertisement must be what unlocks the volume: with
        # /adv and /adv-kem blocked, a client that ignored the stored
        # advertisement and fetched a fresh one could not recover, and
        # any advertisement fetch shows in the proxy events.
        printf 'block-adv,block-adv-kem\n' > "${TANG_PROXY_MODE_FILE}"
        : > "${TANG_PROXY_EVENTS}"
        rlRun "clevis luks unlock -d '${MIG_DEVICE}' -n '${MAPPER_PREFIX}-legacy'" 0 "The legacy binding unlocks from its stored advertisement alone"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-legacy'" 0 "Close the legacy mapper"
        rlRun "grep -Eq '^GET /adv' '${TANG_PROXY_EVENTS}'" 1-255 "No advertisement was fetched during the stored-advertisement unlock"

        printf 'passthrough\n' > "${TANG_PROXY_MODE_FILE}"

        MIG_SLOT="$(clevis luks list -d "${MIG_DEVICE}" | head -1 | cut -d: -f1 | tr -d ' ')"
        rlAssertNotEquals "The migration slot was discovered" "" "${MIG_SLOT:-}"
        rlRun "clevis luks regen -d '${MIG_DEVICE}' -s '${MIG_SLOT}' -q" 0 "Migrate the legacy binding via clevis luks regen"

        rlRun "save_clevis_jwe '${MIG_DEVICE}' '${TMP_DIR}/regen-binding.jwe'" 0 "Extract the regenerated binding JWE"
        rlRun "save_jwe_header '${TMP_DIR}/regen-binding.jwe' '${TMP_DIR}/regen-hdr.json'" 0 "Decode the regenerated binding header"
        rlRun "jq -e '.clevis.\"tang-pqc\".adv == null' '${TMP_DIR}/regen-hdr.json'" 0 "The migrated binding no longer stores the advertisement"
        rlAssertEquals "The migrated binding stays hybrid" "${KEM_ALG}" "$(jq -r '.clevis."tang-pqc".alg // empty' "${TMP_DIR}/regen-hdr.json")"
        rlAssertEquals "The migrated binding carries ECMR and KEM thumbprints" "true" "$(jq -r '.kid and .kem_kid' "${TMP_DIR}/regen-hdr.json")"
        rlAssertEquals "The migration preserves the ECMR key identity" \
            "${LEGACY_KID}" "$(jq -r '.kid // empty' "${TMP_DIR}/regen-hdr.json")"
        rlAssertEquals "The migration preserves the KEM key identity" \
            "${LEGACY_KEM_KID}" "$(jq -r '.kem_kid // empty' "${TMP_DIR}/regen-hdr.json")"

        rlRun "clevis luks unlock -d '${MIG_DEVICE}' -n '${MAPPER_PREFIX}-regen'" 0 "The migrated binding unlocks"
        rlRun "cryptsetup close '${MAPPER_PREFIX}-regen'" 0 "Close the migrated mapper"
    rlPhaseEnd

    rlPhaseStartCleanup
        cleanup
        rlLogInfo "Removed temporary LUKS images and stopped the local Tang servers"
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd

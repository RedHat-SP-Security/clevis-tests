#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/pin-tang
#   Description: tests the tang pin functionality of clevis
#   Author: Jiri Jaburek <jjaburek@redhat.com>
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   Copyright (c) 2017 Red Hat, Inc.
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
#   You should have received a copy of the GNU General Public
#   License along with this program; if not, write to the Free
#   Software Foundation, Inc., 51 Franklin Street, Fifth Floor,
#   Boston, MA 02110-1301, USA.
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

# Include Beaker environment
. /usr/share/beakerlib/beakerlib.sh || exit 1

PACKAGE="clevis"

rlJournalStart
    rlPhaseStartSetup
        rlRun ". ../../TestHelpers/utils.sh" || rlDie "cannot import function script"
        rlRun "rpm -q $PACKAGE || which clevis" 0 "Checking for the presence of clevis rpm"
        rlRun "TmpDir=\$(mktemp -d)" 0 "Creating tmp directory"
        rlRun "pushd $TmpDir"
    rlPhaseEnd

    rlPhaseStart FAIL "tangd setup"
        if legacy_tang; then
            rlRun "mkdir -p tangd/db tangd/cache"
            gen_tang_keys "tangd/db"
            gen_tang_cache "tangd/db" "tangd/cache"
            start_tang_http "tangd/cache" && port="$TANG_HTTP_PORT"
        else
            rlRun "mkdir -p tangd/db"
            gen_tang_keys "tangd/db"
            start_tang_http "tangd/db" && port="$TANG_HTTP_PORT"
        fi

        # The hybrid tang-pqc phases need the full PQC stack: the client
        # (clevis-encrypt-tang-pqc), jose with ML-KEM-768, and a tang server
        # that reports hybrid_recovery. Detect all three here so the phases
        # below are either started or not started at all, not
        # passing-but-empty on hosts with only a partial stack.
        hybrid_tang_pqc_gate "http://localhost:$port"
    rlPhaseEnd

    rlPhaseStart FAIL "clevis encrypt, confirmed interactively"
        echo -n "testing data string" > plain
        expect <<CLEVIS_END
            set timeout 60
            spawn sh -c "clevis encrypt tang '{ \"url\": \"http://localhost:$port\" }' < plain > enc"
            expect {
                {*Do you wish to trust these keys} {send y\\r}
            }
            expect eof
            wait
CLEVIS_END
        rlAssert0 "expect spawning clevis" $?
        grep_b64 "http:" enc
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
        rm -f plain enc plain2
    rlPhaseEnd

    rlPhaseStart FAIL "clevis encrypt, using known thumbprint"
        rlRun "thp=\$(jose jwk thp -i tangd/db/sig.jwk)"
        echo -n "testing data string" > plain
        rlRun "clevis encrypt tang '{ \"url\": \"http://localhost:$port\", \"thp\": \"$thp\" }' < plain > enc"
        grep_b64 "http:" enc
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
        rm -f adv plain enc plain2
    rlPhaseEnd

    rlPhaseStart FAIL "clevis encrypt, using existing adv"
        rlRun "curl -sS -o adv.json \"http://localhost:$port/adv\""
        rlRun "stop_tang_http '$port'" 0 "Stop local Tang server"
        echo -n "testing data string" > plain
        rlRun "clevis encrypt tang '{ \"url\": \"http://localhost:8123\", \"adv\": \"adv.json\" }' < plain > enc"
        grep_b64 "http:" enc
        if legacy_tang; then
            start_tang_http "tangd/cache" 8123 && port="$TANG_HTTP_PORT"
        else
            start_tang_http "tangd/db" 8123 && port="$TANG_HTTP_PORT"
        fi
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
        rlRun "stop_tang_http 8123" 0 "Stop local Tang server"
        if legacy_tang; then
            start_tang_http "tangd/cache" && port="$TANG_HTTP_PORT"
        else
            start_tang_http "tangd/db" && port="$TANG_HTTP_PORT"
        fi
        rm -f adv plain enc plain2
    rlPhaseEnd

    if ${HYBRID_AVAILABLE}; then
    rlPhaseStartTest "clevis encrypt/decrypt tang-pqc (hybrid)"
        start_tang_fault_proxy "http://localhost:$port" || rlFail "Tang fault proxy did not start"
        echo -n "hybrid testing data string" > hybrid-plain
        rlRun "clevis encrypt tang-pqc '{ \"url\": \"${TANG_PROXY_URL}\", \"alg\": \"ML-KEM-768\" }' -y < hybrid-plain > hybrid.jwe" 0 "Encrypt with the hybrid tang-pqc pin"
        rlRun "jose jwe fmt -i- < hybrid.jwe > hybrid-jwe.json" 0 "Convert the compact JWE to general format"
        rlRun "save_jwe_header hybrid-jwe.json hybrid-hdr.json" 0 "Decode the hybrid binding header"
        rlAssertEquals "Hybrid binding uses the tang-pqc pin" "tang-pqc" "$(jq -r '.clevis.pin' hybrid-hdr.json)"
        rlAssertEquals "Hybrid binding records the KEM algorithm" "ML-KEM-768" "$(jq -r '.clevis."tang-pqc".alg' hybrid-hdr.json)"
        rlAssertEquals "Hybrid binding carries ECMR (kid) and KEM (kem_kid) material" "true" "$(jq -r '.kid and .kem_kid' hybrid-hdr.json)"
        rlRun "jq -e '.clevis.\"tang-pqc\".adv | not' hybrid-hdr.json >/dev/null" 0 "Hybrid binding stores no advertisement"
        rlRun "clevis decrypt < hybrid.jwe > hybrid-plain2" 0 "Decrypt through the passthrough proxy"
        rlAssertNotDiffer hybrid-plain hybrid-plain2
    rlPhaseEnd

    if [[ -n "${TANG_PROXY_PID:-}" ]]; then
    rlPhaseStartTest "hybrid decrypt requires both recovery components"
        printf 'block-rec-kem\n' > "${TANG_PROXY_MODE_FILE}"
        rlRun "curl -s -o /dev/null -w '%{http_code}' -X POST '${TANG_PROXY_URL}/rec-kem/healthcheck' | grep -q 404" 0 "Proxy confirms /rec-kem is blocked (404)"
        : > "${TANG_PROXY_EVENTS}"
        if clevis decrypt < hybrid.jwe > hybrid-rec-kem-fail.out 2>&1; then
            rlFail "Hybrid decrypt succeeded while /rec-kem was unavailable"
            rlLogInfo "Unexpected decrypt output: $(<hybrid-rec-kem-fail.out)"
        else
            rlPass "Hybrid decrypt failed when the KEM component was unavailable"
            rlLogInfo "Expected decrypt error: $(<hybrid-rec-kem-fail.out)"
        fi
        rlRun "grep -Eq '(^|[[:space:]])/rec-kem/' '${TANG_PROXY_EVENTS}'" 0 "KEM recovery was attempted"

        printf 'block-rec\n' > "${TANG_PROXY_MODE_FILE}"
        rlRun "curl -s -o /dev/null -w '%{http_code}' -X POST '${TANG_PROXY_URL}/rec/healthcheck' | grep -q 404" 0 "Proxy confirms /rec is blocked (404)"
        : > "${TANG_PROXY_EVENTS}"
        if clevis decrypt < hybrid.jwe > hybrid-rec-fail.out 2>&1; then
            rlFail "Hybrid decrypt succeeded while /rec was unavailable"
            rlLogInfo "Unexpected decrypt output: $(<hybrid-rec-fail.out)"
        else
            rlPass "Hybrid decrypt failed when the ECMR component was unavailable"
            rlLogInfo "Expected decrypt error: $(<hybrid-rec-fail.out)"
        fi
        rlRun "grep -Eq '(^|[[:space:]])/rec/' '${TANG_PROXY_EVENTS}'" 0 "ECMR recovery was attempted"
    rlPhaseEnd
    fi
    fi

    rlPhaseStartCleanup
        rlRun "stop_tang_fault_proxy" 0 "Stop the tang fault proxy"
        rlRun "stop_tang_http '$port'" 0 "Stop local Tang server"
        rlRun "popd"
        rlRun "rm -r $TmpDir" 0 "Removing tmp directory"
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd

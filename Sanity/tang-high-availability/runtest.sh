#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/tang-high-availability
#   Description: verifies sharing keys between tang servers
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

# gen_tang_keys()/gen_tang_cache() come from TestHelpers/utils.sh (sourced
# in Setup). These used to be local wrappers around tangd-keygen; they were
# removed so that sourcing utils.sh cannot silently redefine them mid-run.
PACKAGE="clevis"

rlJournalStart
    rlPhaseStartSetup
        rlRun "rpm -q $PACKAGE || which clevis" 0 "Checking for the presence of clevis rpm"
        rlRun ". ../../TestHelpers/utils.sh" || rlDie "cannot import function script"
        rlRun "TmpDir=\$(mktemp -d)" 0 "Creating tmp directory"
        rlRun "pushd $TmpDir"
    rlPhaseEnd

    rlPhaseStart FAIL "tangd setup"
        if legacy_tang; then
            rlRun "mkdir -p tangd/db tangd/cache tangd/cache2"
            gen_tang_keys "tangd/db"
            gen_tang_cache "tangd/db" "tangd/cache"
            gen_tang_cache "tangd/db" "tangd/cache2"
            start_tang_http "tangd/cache" && port="$TANG_HTTP_PORT"
        else
            rlRun "mkdir -p tangd/cache tangd/cache2"
            gen_tang_keys "tangd/cache"
            rlRun "cp -a tangd/cache/* tangd/cache2"
            start_tang_http "tangd/cache" && port="$TANG_HTTP_PORT"
        fi

        # The hybrid tang-pqc phase needs the full PQC stack (the client,
        # jose with ML-KEM-768 and a hybrid-capable tang); without it the
        # phase below is not started at all.
        hybrid_tang_pqc_gate "http://localhost:$port"
    rlPhaseEnd

    rlPhaseStart FAIL "clevis encrypt using first server, decrypt using second"
        rlRun "curl -sS -o adv.json \"http://localhost:$port/adv\""
        echo -n "testing data string" > plain
        rlRun "clevis encrypt tang '{ \"url\": \"http://localhost:$port\", \"adv\": \"adv.json\" }' < plain > enc"
        rlRun "jose jwe fmt -i- < enc | jose fmt -j- -Og protected -u- | jose b64 dec -i- | grep -q 'http://localhost:$port'" 0 "The binding stores the http URL"
        rlRun "stop_tang_http '$port'" 0 "Stop first Tang server"
        start_tang_http "tangd/cache2" "$port" && port="$TANG_HTTP_PORT"
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
        rm -f adv plain enc plain2
    rlPhaseEnd

    if ${HYBRID_AVAILABLE}; then
    rlPhaseStart FAIL "clevis encrypt tang-pqc using first server, decrypt using second"
        # The classical phase above leaves the second server's cache
        # running; switch back to the first server's key cache so the
        # hybrid round-trip exercises failover between the two caches
        # and not a restart of the same one.
        rlRun "stop_tang_http '$port'" 0 "Stop the second Tang server"
        start_tang_http "tangd/cache" "$port" || rlDie "Could not restart the first Tang server on port $port"
        # The sig key location depends on the tang layout (legacy db or
        # direct-served cache); either way both servers share it.
        thp="$(jose jwk thp -i tangd/cache/sig.jwk 2>/dev/null || jose jwk thp -i tangd/db/sig.jwk)"
        echo -n "hybrid testing data string" > plain
        rlRun "clevis encrypt tang-pqc '{ \"url\": \"http://localhost:$port\", \"thp\": \"${thp}\", \"alg\": \"ML-KEM-768\" }' < plain > enc" \
            0 "Encrypt with the hybrid tang-pqc pin against the first server"
        rlRun "jose jwe fmt -i- < enc | jose fmt -j- -Og protected -u- | jose b64 dec -i- | grep -q 'http://localhost:$port'" 0 "The binding stores the http URL"
        rlRun "stop_tang_http '$port'" 0 "Stop first Tang server"
        start_tang_http "tangd/cache2" "$port" && port="$TANG_HTTP_PORT"
        rlRun "clevis decrypt < enc > plain2" 0 "Decrypt the hybrid binding against the second server"
        rlAssertNotDiffer plain plain2
        rm -f plain enc plain2
    rlPhaseEnd
    fi

    rlPhaseStartCleanup
        rlRun "stop_tang_http '$port'" 0 "Stop Tang server"
        rlRun "popd"
        rlRun "rm -r $TmpDir" 0 "Removing tmp directory"
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd

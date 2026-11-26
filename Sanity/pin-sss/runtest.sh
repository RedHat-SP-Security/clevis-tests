#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/pin-sss
#   Description: tests the sss pin functionality of clevis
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

# TODO: rewrite this test to use non-tang pins, possibly
#       a local-key-file pin or something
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

        if packageVersion=$(rpm -q ${PACKAGE} --qf '%{name}-%{version}-%{release}\n' 2>/dev/null); then
            rlTestVersion "${packageVersion}" '>=' 'clevis-15-8' && checkTangURL=true || checkTangURL=false
        else
            checkTangURL=true
        fi
        rlLog "Checking Tang URL in the error output: $checkTangURL"
    rlPhaseEnd

    rlPhaseStart FAIL "tangd setup"
        if legacy_tang; then
            rlRun "mkdir -p tangd/db{1,2,3} tangd/cache{1,2,3}"
            gen_tang_keys "tangd/db1"
            gen_tang_cache "tangd/db1" "tangd/cache1"
            gen_tang_keys "tangd/db2"
            gen_tang_cache "tangd/db2" "tangd/cache2"
            gen_tang_keys "tangd/db3"
            gen_tang_cache "tangd/db3" "tangd/cache3"
            start_tang_http "tangd/cache1" && port1="$TANG_HTTP_PORT"
            start_tang_http "tangd/cache2" && port2="$TANG_HTTP_PORT"
            start_tang_http "tangd/cache3" && port3="$TANG_HTTP_PORT"
        else
            rlRun "mkdir -p tangd/cache{1,2,3}"
            gen_tang_keys "tangd/cache1"
            gen_tang_keys "tangd/cache2"
            gen_tang_keys "tangd/cache3"
            start_tang_http "tangd/cache1" && port1="$TANG_HTTP_PORT"
            start_tang_http "tangd/cache2" && port2="$TANG_HTTP_PORT"
            start_tang_http "tangd/cache3" && port3="$TANG_HTTP_PORT"
        fi
    rlPhaseEnd

    if ! rpm -q clevis &>/dev/null || [ $(rpm -q --queryformat '%{VERSION}' clevis) -ge 15 ]; then
        # Tests feature added in clevis-15.1 for RHEL-8.4
        rlPhaseStart FAIL "Valid sss config with wrong tang config"
            rlRun "curl -sS -o adv1.json \"http://localhost:$port1/adv\""
            rlRun "curl -sS -o adv2.json \"http://localhost:$port2/adv\""
            echo -n "testing data string" > plain
            rlRun "clevis encrypt sss '{
                    \"t\": 2,
                    \"pins\": {
                        \"tang\": [
                            { \"url\": \"http://wronghost\", \"adv\": \"adv1.json\" },
                            { \"url\": \"http://localhost:9999\", \"adv\": \"adv2.json\" },
                            { \"url\": \"http://localhost:$port1\", \"adv\": \"nonexisting_file\" }
                        ]
                    }
                }' < plain > enc" 1 "Valid sss config with wrong tang config"
        rlPhaseEnd
    fi

    rlPhaseStart FAIL "clevis setup, encrypt using t=2 and 3 servers"
        rlRun "curl -sS -o adv1.json \"http://localhost:$port1/adv\""
        rlRun "curl -sS -o adv2.json \"http://localhost:$port2/adv\""
        rlRun "curl -sS -o adv3.json \"http://localhost:$port3/adv\""
        echo -n "testing data string" > plain
        rlRun "clevis encrypt sss '{
                \"t\": 2,
                \"pins\": {
                    \"tang\": [
                        { \"url\": \"http://localhost:$port1\", \"adv\": \"adv1.json\" },
                        { \"url\": \"http://localhost:$port2\", \"adv\": \"adv2.json\" },
                        { \"url\": \"http://localhost:$port3\", \"adv\": \"adv3.json\" }
                    ]
                }
            }' < plain > enc" 0 "clevis setup, encrypt using t=2 and 3 servers"
    rlPhaseEnd

    rlPhaseStart FAIL "clevis decrypt, all tang servers available"
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
    rlPhaseEnd

    rlPhaseStart FAIL "clevis decrypt, no servers available"
        rlRun "stop_tang_http '$port1'" 0 "Stop first Tang server"
        rlRun "stop_tang_http '$port2'" 0 "Stop second Tang server"
        rlRun "stop_tang_http '$port3'" 0 "Stop third Tang server"
        rlRun -s "clevis decrypt < enc > plain2" 1
        $checkTangURL && rlAssertGrep "http://localhost" $rlRun_LOG
        rm $rlRun_LOG
        rlAssertDiffer plain plain2
    rlPhaseEnd

    rlPhaseStart FAIL "clevis decrypt, one server available"
        start_tang_http "tangd/cache1" "$port1" && port1="$TANG_HTTP_PORT"
        rlRun -s "clevis decrypt < enc > plain2" 1
        $checkTangURL && rlAssertGrep "http://localhost" $rlRun_LOG
        rm $rlRun_LOG
        rlAssertDiffer plain plain2
    rlPhaseEnd

    rlPhaseStart FAIL "clevis decrypt, two servers available"
        start_tang_http "tangd/cache3" "$port3" && port3="$TANG_HTTP_PORT"
        rlRun -s "clevis decrypt < enc > plain2"
        $checkTangURL && rlAssertGrep "http://localhost" $rlRun_LOG
        rm $rlRun_LOG
        rlAssertNotDiffer plain plain2
    rlPhaseEnd

    rlPhaseStartCleanup
        rlRun "stop_tang_http '$port1'" 0 "Stop first Tang server"
        # Second Tang server was already stopped in the previous phase.
        rlRun "stop_tang_http '$port3'" 0 "Stop third Tang server"
        rlRun "popd"
        rlRun "rm -r $TmpDir" 0 "Removing tmp directory"
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd

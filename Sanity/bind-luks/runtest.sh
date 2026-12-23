#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/bind-luks
#   Description: uses LUKS block device to test clevis luksmeta binding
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
        rlRun "rpm -q $PACKAGE || which clevis" 0 "Checking for the presence of clevis rpm"
        # Include utils library containing critical functions
        rlRun ". ../../TestHelpers/utils.sh" || rlDie "cannot import function script"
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

        # The hybrid tang-pqc phase needs the full PQC stack: the client
        # (clevis-encrypt-tang-pqc), jose with ML-KEM-768, and a tang server
        # that reports hybrid_recovery. Detect all three here so the phase
        # below is either started or not started at all.
        hybrid_tang_pqc_gate "http://localhost:$port"
    rlPhaseEnd

    luks_setup

    rlPhaseStart FAIL "clevis bind-luks, confirmed interactively"
        if rlIsRHEL '<8'; then
            [ -z "$(luksmeta show -d "$lodev" -s 1)" ] || rlFail "existing luksmeta data found in slot 1"
        fi

        expect <<CLEVIS_END
            set timeout 60
            spawn sh -c "clevis luks bind -d $lodev tang '{ \"url\": \"http://localhost:$port\" }'"
            expect {
                {*Do you wish to trust these keys} {send y\\r; exp_continue}
                {*Do you wish to initialize} {send y\\r; exp_continue}
                {*Enter existing LUKS password} {send redhat123\\r; exp_continue}
            }
            exit [lindex [wait] 3]
CLEVIS_END
        rlAssert0 "expect spawning clevis" $?

        if rlIsRHEL '<8'; then
            [ "$(luksmeta show -d "$lodev" -s 1)" ] || rlFail "no luksmeta data found in slot 1"
        fi
    rlPhaseEnd

    luks_destroy
    luks_setup

    rlPhaseStart FAIL "clevis bind-luks, batch mode"
        rlRun "thp=\$(jose jwk thp -i tangd/db/sig.jwk)"

        if rlIsRHEL '<8'; then
            [ -z "$(luksmeta show -d "$lodev" -s 1)" ] || rlFail "existing luksmeta data found in slot 1"
        fi

        rlRun "clevis luks bind -f -k pwfile -d \"$lodev\" tang '{ \"url\": \"http://localhost:$port\", \"thp\": \"$thp\" }'" 0

        if rlIsRHEL '<8'; then
            [ "$(luksmeta show -d "$lodev" -s 1)" ] || rlFail "no luksmeta data found in slot 1"
        fi
    rlPhaseEnd

    if ${HYBRID_AVAILABLE}; then
        luks_destroy

        rlPhaseStart FAIL "hybrid cryptsetup setup"
            # The hybrid phase inspects LUKS2 token metadata, so the device
            # must be explicitly LUKS2 regardless of the system's default
            # format. luks_destroy removes pwfile, so it is recreated here.
            rlRun "dd if=/dev/zero of=hybrid-loopfile bs=100M count=1" 0 "Create hybrid test loop file"
            rlRun "lodev=\$(losetup -f --show hybrid-loopfile)" 0 "Attach hybrid loop device"
            echo -n redhat123 > pwfile
            rlRun "cryptsetup luksFormat --type luks2 --batch-mode --key-file pwfile \"\$lodev\"" 0 "Format hybrid LUKS2 device"
        rlPhaseEnd

        rlPhaseStartTest "clevis bind-luks tang-pqc (hybrid)"
        rlRun "clevis luks bind -y -f -k pwfile -d \"$lodev\" tang-pqc '{ \"url\": \"http://localhost:$port\", \"alg\": \"ML-KEM-768\" }'" 0 "Bind LUKS2 with the hybrid tang-pqc pin"
        rlRun "save_clevis_jwe \"$lodev\" hybrid-token.jwe" 0 "Extract the hybrid binding JWE from LUKS2 metadata"
        rlRun "save_jwe_header hybrid-token.jwe hybrid-hdr.json" 0 "Decode the hybrid binding header"
        rlAssertEquals "Hybrid binding uses the tang-pqc pin" "tang-pqc" "$(jq -r '.clevis.pin' hybrid-hdr.json)"
        rlAssertEquals "Hybrid binding records the KEM algorithm" "ML-KEM-768" "$(jq -r '.clevis."tang-pqc".alg' hybrid-hdr.json)"
        rlAssertEquals "Hybrid binding carries ECMR (kid) and KEM (kem_kid) material" "true" "$(jq -r '.kid and .kem_kid' hybrid-hdr.json)"
        rlRun "jq -e '.clevis.\"tang-pqc\".adv | not' hybrid-hdr.json >/dev/null" 0 "Hybrid binding stores no advertisement"
        rlRun "clevis luks unlock -d \"$lodev\" -n clevis-hybrid-bind" 0 "Unlock through the hybrid binding"
        rlRun "cryptsetup close clevis-hybrid-bind" 0 "Close the hybrid mapper"
    rlPhaseEnd

        rlPhaseStart FAIL "hybrid cryptsetup destroy"
            rlRun "losetup -d \"\$lodev\"" 0 "Detach hybrid loop device"
            rlRun "rm -f hybrid-loopfile" 0 "Remove hybrid loop file"
        rlPhaseEnd
    fi

    rlPhaseStartCleanup
        rlRun "stop_tang_http '$port'" 0 "Stop local Tang server"
        rlRun "popd"
        rlRun "rm -r $TmpDir" 0 "Removing tmp directory"
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd

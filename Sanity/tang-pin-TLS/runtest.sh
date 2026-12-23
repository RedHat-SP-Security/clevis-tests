#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /CoreOS/clevis/Sanity/tang-pin-TLS
#   Description: tests the tang pin functionality of clevis.
#                This version requires a TLS connection.
#   Author: Patrik Koncity <pkoncity@redhat.com>
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

# Include Beaker environment
. /usr/share/beakerlib/beakerlib.sh || exit 1

# --- Configuration ---
# Set the TLS certificate algorithm via the CRYPTO_ALG environment variable.
CRYPTO_ALG=${CRYPTO_ALG:-RSA}
# Use the Process ID to create a unique name for the trusted certificate
UNIQUE_CERT_FILE="temp-tang-cert-$$.crt"

# Copies the certificate to the system trust store with a unique name.
trust_cert() {
    rlRun "cp server.crt /etc/pki/ca-trust/source/anchors/$UNIQUE_CERT_FILE"
    rlRun "update-ca-trust"
}

# Removes the unique certificate from the system trust store.
untrust_cert() {
    rlRun "rm -f /etc/pki/ca-trust/source/anchors/$UNIQUE_CERT_FILE"
    rlRun "update-ca-trust"
}

PACKAGE="clevis"

SKIP_TEST=false

rlJournalStart
    rlPhaseStartSetup
        rlRun ". ../../TestHelpers/utils.sh" || rlDie "cannot import function script"
        rlLog "TLS Certificate Algorithm: $CRYPTO_ALG"
        rlLog "TLS is ENABLED for this run."

        if is_fips_enabled && [ "$CRYPTO_ALG" = "ML-DSA-65" ]; then
            rlLog "FIPS mode detected: ML-DSA-65 (post-quantum) is not available in FIPS mode, skipping test"
            SKIP_TEST=true
        fi

        if [ "$SKIP_TEST" != true ]; then
            rlRun "TmpDir=\$(mktemp -d)" 0 "Creating tmp directory"
            rlRun "pushd $TmpDir"
            rlRun "gen_tls_cert ${CRYPTO_ALG} 'server.key' 'server.crt'"
            trust_cert
        fi
    rlPhaseEnd

  if [ "$SKIP_TEST" != true ]; then
    rlPhaseStart FAIL "tangd setup"
        # NOTE: This 'legacy_tang' check is from an old script version and will likely fail.
        # It's better to remove this if/else block if you only support modern tang.
        if [ -x /usr/libexec/tangd-update ]; then
            rlRun "mkdir -p tangd/db tangd/cache"
            gen_tang_keys "tangd/db"
            gen_tang_cache "tangd/db" "tangd/cache"
            port=$(start_tang_fn "tangd/cache")
        else
            rlRun "mkdir -p tangd/db"
            gen_tang_keys "tangd/db"
            port=$(start_tang_fn "tangd/db")
        fi

        # The hybrid tang-pqc phase needs the full PQC stack: the client
        # (clevis-encrypt-tang-pqc), jose with ML-KEM-768, and a tang
        # server that reports hybrid_recovery over TLS. The certificate
        # is already trusted system-wide, so the gate probe needs no
        # extra flags.
        hybrid_tang_pqc_gate "https://localhost:$port"
    rlPhaseEnd

    rlPhaseStart FAIL "clevis encrypt, confirmed interactively (HTTPS)"
        echo -n "testing data string" > plain
        expect <<CLEVIS_END
            set timeout 60
            spawn sh -c "clevis encrypt tang '{ \"url\": \"https://localhost:$port\" }' < plain > enc"
            expect {
                {*Do you wish to trust these keys} {send y\\r}
            }
            expect eof
            wait
CLEVIS_END
        rlAssert0 "expect spawning clevis" $?
        rlRun "jose jwe fmt -i- < enc | jose fmt -j- -Og protected -u- | jose b64 dec -i- | grep -q 'https://localhost:$port'" 0 "The binding stores the https URL"
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
        rm -f plain enc plain2
    rlPhaseEnd

    rlPhaseStart FAIL "clevis encrypt, using known thumbprint (HTTPS)"
        rlRun "thp=\$(jose jwk thp -i tangd/db/sig.jwk)"
        echo -n "testing data string" > plain
        rlRun "clevis encrypt tang '{ \"url\": \"https://localhost:$port\", \"thp\": \"$thp\" }' < plain > enc"
        rlRun "jose jwe fmt -i- < enc | jose fmt -j- -Og protected -u- | jose b64 dec -i- | grep -q 'https://localhost:$port'" 0 "The binding stores the https URL"
        rlRun "clevis decrypt < enc > plain2"
        rlAssertNotDiffer plain plain2
        rm -f adv plain enc plain2
    rlPhaseEnd

    if ${HYBRID_AVAILABLE}; then
    rlPhaseStart FAIL "hybrid tang-pqc pin over TLS (HTTPS)"
        rlRun "thp=\$(jose jwk thp -i tangd/db/sig.jwk)"
        echo -n "hybrid testing data string" > plain
        rlRun "clevis encrypt tang-pqc '{ \"url\": \"https://localhost:$port\", \"thp\": \"$thp\", \"alg\": \"ML-KEM-768\" }' < plain > enc" \
            0 "Encrypt with the hybrid tang-pqc pin over TLS"
        rlRun "jose jwe fmt -i- < enc | jose fmt -j- -Og protected -u- | jose b64 dec -i- | grep -q 'https://localhost:$port'" 0 "The binding stores the https URL"
        rlRun "clevis decrypt < enc > plain2" 0 "Decrypt the hybrid binding over TLS"
        rlAssertNotDiffer plain plain2
        rm -f plain enc plain2
    rlPhaseEnd
    fi

  fi # SKIP_TEST

    rlPhaseStartCleanup
        if [ "$SKIP_TEST" != true ]; then
            stop_tang_fn "$port"
            rlRun "popd"
            untrust_cert
            rlRun "rm -r $TmpDir" 0 "Removing tmp directory"
        fi
    rlPhaseEnd
rlJournalPrintText
rlJournalEnd
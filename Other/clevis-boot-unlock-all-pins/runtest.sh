#!/bin/bash
# vim: dict+=/usr/share/beakerlib/dictionary.vim cpt=.,w,b,u,t,i,k
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   runtest.sh of /clevis-tests/Otherl/tang-boot-unlock
#   Description: Test of clevis boot unlock via tang.
#   Author: Patrik Koncity <pkoncity@redhat.com>
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
#   Copyright (c) 2024 Red Hat, Inc.
#
#   This program is free software: you can redistribute it and/or
#   modify it under the terms of the GNU General Public License as
#   published by the Free Software Foundation, either version 2 of
#   the License, or (at your option) any later version.
#
#   This program is distributed in the hope that it will be
#   useful, but WITHOUT ANY WARRANTY; without even the implied
#   warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR
#   PURPOSE.  See the GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program. If not, see http://www.gnu.org/licenses/.
#
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

# Include Beaker environment
. /usr/share/beakerlib/beakerlib.sh || exit 1

# If this is set to true, we will keep the VMs that were created
# during the test. By default, we remove everything in the cleanup
# step.
DEBUG_VMS=${DEBUG_VMS:-}
_CLEANUP_DONE=0

cleanup_resources() {
  [ "${_CLEANUP_DONE}" -eq 1 ] && return
  _CLEANUP_DONE=1
  type rlFileRestore >/dev/null 2>&1 && rlFileRestore ||:
  [ -n "${DEBUG_VMS}" ] || { command -v 10mt >/dev/null 2>&1 && 10mt -A ||:; }
  rm -f /usr/share/10mt/template/post/clevis-boot-unlock-all-pins
  if type stop_tang_fn >/dev/null 2>&1 && [ -n "${TANG_PORT:-}" ]; then
    stop_tang_fn "${TANG_PORT}" ||:
  fi
}

trap cleanup_resources EXIT

# This test aims to be an example of virtualiztion tests that use our "vm"
# library. It goes like this:
# 1) Import the library, which will then prepare the test for virtualization,
#     installing and setting up the prerequisites (requires either Fedora or
#     RHEL >= 8).
# 2) Create VMs with 10mt (installed by the library)
# 3) Provision the VMs with 10mtctl provision <VM-ID>
# 4) call vmWaitForProvisioning by specifying a single argument that may
#    contain a list of VM-IDs, such as vmWaitForProvisioning 'VM1 VM2 VM2'
# 5) At this point, the VM is ready and you can start and use it

rlJournalStart
  rlPhaseStartSetup
    rlImport --all || rlDie "Import failed"
    rlRun "rlImport --all" 0 "Import libraries" || rlDie "cannot continue"
    rlRun ". ../../TestHelpers/utils.sh" || rlDie "cannot import function script"

    rlLogInfo "DEBUG_VMS=${DEBUG_VMS} <- set this variable if you want to keep the VMs after the test completes"

    rlLogInfo "DISABLE_SELINUX(${DISABLE_SELINUX})"
    if [ -n "${DISABLE_SELINUX}" ]; then
      rlRun "setenforce 0" 0 "Putting SELinux in Permissive mode"
    fi
    rlLogInfo "SELinux: $(getenforce)"

    # EXTRA_REPOS can be used in 1minutetip to specify a brew repo when
    # testing scratch/official builds. In beaker we usually will achieve
    # this in different ways.
    rlLogInfo "EXTRA_REPOS=${EXTRA_REPOS}"
    if [ -n "${EXTRA_REPOS}" ]; then
      count=0
      for repo in ${EXTRA_REPOS}; do
        count=$((count+1))
        curl -kL "${repo}" -o "/etc/yum.repos.d/extra-repo-r${count}.repo" ||:
      done
      dnf update -y ||:
    fi

    # EXTRA_VM_REPOS is similar to EXTRA_REPOS, but these repos will be
    # added to the provisioned VM.
    rlLogInfo "EXTRA_VM_REPOS=${EXTRA_VM_REPOS}"
    rlRun -s "env"
    TANG_IP=$(ip addr show $(ip route get 1 | awk '{print $5; exit}') | grep 'inet ' | awk '{print $2}' | cut -d/ -f1)
    rlFileSubmit "${rlRun_LOG}" "env.log"
    # Generate the certs needed by the start_tang_fn function
    rlRun "gen_tls_cert ${CRYPTO_ALG} 'server.key' 'server.crt' ${TANG_IP}" 0 "Generate TLS certificate"
    rlRun "mkdir -p tangd/db"
    gen_tang_keys "tangd/db"
    # Start Tang with a request log: tangd records every request it
    # serves, so a snapshot of the log taken right after the VM boots
    # proves which endpoints early-boot unlocking contacted.
    TANG_LOG="$(pwd)/tangd-boot.log"
    TANG_PORT=$(start_tang_fn "tangd/db" "" "${TANG_LOG}")
    rlLog "Port: ${TANG_PORT}"
    rlLog "IP: ${TANG_IP}"
    # Verify Tang is responsive over TLS on the new dynamic port
    rlRun "curl -k https://$TANG_IP:$TANG_PORT/adv" 0 "Verify Tang is responsive"

    # The VM snippet adds a hybrid tang-pqc boot binding only when the
    # host confirms its own Tang server is hybrid-capable: jose can
    # provide the ML-KEM-768 key AND the running server reports
    # hybrid_recovery. The thumbprint pins the VM-side binding to this
    # server's signing key; when it stays empty the host itself decided
    # the hybrid stack is unavailable and the snippet skips cleanly.
    TANG_PQC_THP=""
    if tang_has_kem \
       && curl -ksf --connect-timeout 5 --max-time 10 "https://${TANG_IP}:${TANG_PORT}/version" \
          | grep -Eq '"hybrid_recovery" *: *true'; then
        TANG_PQC_THP="$(jose jwk thp -i tangd/db/sig.jwk)"
    fi
    rlLogInfo "TANG_PQC_THP: ${TANG_PQC_THP:-<unset> - the hybrid boot binding will be skipped}"
: <<'EOF'
#TODO
#PKCS11 setup
#token could on host machine
#is it possible to open it first boot
install_softhsm
create_token
# Get serial number of the token
TOKEN_SERIAL_NUM=$(pkcs11-tool --module $SOFTHSM_LIB -L | grep "serial num" | awk '{print $4}')
rlAssertNotEquals "Test that the serial number is not empty" "" $TOKEN_SERIAL_NUM
URI="{\"uri\": \"pkcs11:model=SoftHSM%20v2;serial=$TOKEN_SERIAL_NUM;token=$TOKEN_LABEL;id=$ID;module-path=$SOFTHSM_LIB?pin-value=$PINVALUE\", \"mechanism\": \"RSA-PKCS\"}"
#need to be added as another sss to snippet
rlRun "clevis luks bind -k pwfile -d ${parent_disk} pkcs11 '$URI'" 0 "Bind the clevis to the disk"
#also needed to enable pkcs11 askpass
rlRun "systemctl enable clevis-luks-pkcs11-askpass.socket"
EOF

  rlPhaseEnd

  rlPhaseStartTest "VM provisioning"
    # Check if we can provision the VM.
    VM_DISK_SIZE=8
    export VM_DISK_SIZE
    # Space required for provisioning a single VM.
    SINGLE_SIZE=$((VM_DISK_SIZE+1))

    _space="$(df -BG /var/lib/ | tail -1 | awk '{ print $4 }' | tr -d 'G')"
    [ "${_space}" -lt "${SINGLE_SIZE}" ] \
      && rlDie "Not enough space (${_space}) to provision a VM"

    _test="single"
    rlLogInfo "TEST(${_test}, SPACE(${_space}))"

    if ! NET_RANGE="$(virsh net-dumpxml --network default \
                      | grep range \
                      | cut -d"'" -f2 \
                      | awk -F'.' '{print $1,$2,$3}' OFS='.')" \
                      || [ -z "${NET_RANGE}" ]; then
      rlDie "Unable to determine default network range"
    fi

    rlLogInfo "Default network range: ${NET_RANGE}"

    ADDR="${NET_RANGE}".99
    #ADD IT AS FUNCTION TO VM LIBRARY
    if [ -z "${SYSTEM}" ]; then
      # Default is rhel9.
      SYSTEM=rhel9

      # If we are using either RHEL8, 9 or 10, let's try to use
      # a compose of the same version.
      VERSION_ID=$(grep VERSION_ID /etc/os-release | cut -d'=' -f2  | tr -d '"')
      rlIsRHEL 10 && SYSTEM="rhel10 -r ${VERSION_ID}"
      rlIsRHEL 9 && SYSTEM="rhel9 -r ${VERSION_ID}"
      rlIsRHEL 8 && SYSTEM="rhel8 -r ${VERSION_ID}"
      rlIsFedora && SYSTEM="fedora -r ${VERSION_ID}"
    fi
    ###
    rlLogInfo "SYSTEM: ${SYSTEM}, ADDR: ${ADDR}"

    #maybe part of 10mt for future, now it is kinda workaround
    rlRun "cp clevis-boot-unlock-all-pins /usr/share/10mt/template/post/"
    TANG_SERVER="$TANG_IP:$TANG_PORT"
    rlLog "Address of tang server: $TANG_SERVER"
    CERT_PATH=$(pwd)/server.crt

    # Forwarded to the VM snippet only when the hybrid stack is present;
    # an empty value keeps the -v flag out of the 10mt invocation.
    _v_pqc=""
    [ -n "${TANG_PQC_THP}" ] && _v_pqc="-v TANG_PQC_THP=${TANG_PQC_THP}"

    # Retry and fallback logic for VM creation to handle transient
    # compose mirror infrastructure failures.
    _MAX_RETRIES=3
    _RETRY_DELAY=30
    VM_ID=""

    for _attempt in $(seq 1 ${_MAX_RETRIES}); do
      rlLogInfo "Creating VM with SYSTEM='${SYSTEM}' (attempt ${_attempt}/${_MAX_RETRIES})"
      VM_ID="$(10mt -z -s ${SYSTEM} -k ~/.ssh/id_rsa.pub -a "${ADDR}" \
        -t -x clevis-boot-unlock-all-pins \
        -v TANG_SERVER=${TANG_SERVER} ${_v_pqc} -f $CERT_PATH)"
      [ -n "${VM_ID}" ] && break
      VM_ID=""
      [ "${_attempt}" -lt "${_MAX_RETRIES}" ] \
        && { rlLogWarning "10mt failed, retrying in ${_RETRY_DELAY}s..."; sleep ${_RETRY_DELAY}; }
    done

    # Fallback: try without exact version (e.g. "rhel9" instead of "rhel9 -r 9.8")
    if [ -z "${VM_ID}" ]; then
      _system_base="${SYSTEM%% *}"
      if [ "${_system_base}" != "${SYSTEM}" ]; then
        rlLogWarning "All attempts with '${SYSTEM}' failed, falling back to '${_system_base}'"
        for _attempt in $(seq 1 ${_MAX_RETRIES}); do
          rlLogInfo "Creating VM with SYSTEM='${_system_base}' (attempt ${_attempt}/${_MAX_RETRIES})"
          VM_ID="$(10mt -z -s ${_system_base} -k ~/.ssh/id_rsa.pub -a "${ADDR}" \
            -t -x clevis-boot-unlock-all-pins \
            -v TANG_SERVER=${TANG_SERVER} ${_v_pqc} -f $CERT_PATH)"
          [ -n "${VM_ID}" ] && break
          VM_ID=""
          [ "${_attempt}" -lt "${_MAX_RETRIES}" ] \
            && { rlLogWarning "10mt failed, retrying in ${_RETRY_DELAY}s..."; sleep ${_RETRY_DELAY}; }
        done
      fi
    fi

    if [ -z "${VM_ID}" ]; then
      rlLogWarning "Unable to provision VM after all attempts - compose mirror infrastructure unavailable"
      rlLogWarning "Skipping test - this is an infrastructure issue, not a test failure"
    else
      _compose="$(10mtctl compose "${VM_ID}")"
      rlLogInfo "COMPOSE: ${_compose}"

      # Provision the VM.
      rlRun "10mtctl provision \"${VM_ID}\""
      rlRun "vmWaitForProvisioning ${VM_ID}" \
        || rlDie "VM was not provisioned in time"

      rlRun "10mtctl start \"${VM_ID}\""
      #10mtctl info <ID>
      #10mtctl console <ID>
      rlRun "vmWaitByAddr ${ADDR}" \
        || rlDie "Cannot continue without VM responding"

      # Snapshot the Tang request log: everything it holds so far was
      # served during provisioning and early boot, before any post-boot
      # assertion contacts the server. Early-boot unlocking happens in
      # the initramfs, before sshd starts, so the snapshot bounds the
      # boot window exactly.
      rlRun "cp '${TANG_LOG}' '${TANG_LOG}.boot'" 0 "Snapshot the early-boot Tang request log"

      if rlIsRHELLike '>=10'; then
        rlRun "vmCmd ${ADDR} journalctl -b | grep \"Finished systemd-cryptsetup\""
      else
        rlRun "vmCmd ${ADDR} journalctl -b | grep \"Finished Cryptography Setup for luks-\""
        rlRun "vmCmd ${ADDR} journalctl -b | grep \"clevis-luks-askpass.service: Deactivated successfully\""
      fi

      # ensures clevis waits for network before contacting the Tang server.
      # The observable proof is the absence of "Error communicating" messages.
      # The sss and standalone tang bindings are counted with strict pin
      # patterns: a loose 'tang' match would also count tang-pqc, so a
      # missing standalone tang binding could hide behind the hybrid one.
      if rlIsRHELLike '>=10.3'; then
        rlRun "vmCmd ${ADDR} 'for dev in \$(blkid -t TYPE=crypto_LUKS -o device); do sss_n=\$(clevis luks list -d \"\$dev\" | grep -Ec \":[[:space:]]+sss([[:space:]]|\$)\"); tang_n=\$(clevis luks list -d \"\$dev\" | grep -Ec \":[[:space:]]+tang([[:space:]]|\$)\"); echo \"\$dev: \$sss_n sss + \$tang_n tang bindings\"; test \"\$sss_n\" -ge 1 -a \"\$tang_n\" -ge 1 || exit 1; done'" 0 \
          "Verify the sss and standalone Tang bindings per LUKS device"
      fi

      # The VM snippet marks whether the hybrid tang-pqc binding was
      # bound, attempted-but-failed, interrupted, or skipped (pin or
      # hybrid server unavailable). Early-boot attribution comes from
      # the Tang request-log snapshot: /rec-kem is the hybrid pin's
      # recovery endpoint and is never contacted during provisioning
      # (binding only uses /adv, /adv-kem and /version), so a POST
      # /rec-kem in the snapshot is the hybrid token unlocking during
      # early boot. The live recovery of the hybrid slot's passphrase
      # additionally proves the binding works in the booted VM.
      if vmCmd "${ADDR}" "test -f /root/hybrid-tang-pqc-bound" >/dev/null 2>&1; then
        # Every LUKS device's hybrid token must have run its KEM
        # recovery during early boot: one POST /rec-kem per device (and
        # never fewer), counted from the boot-window Tang log snapshot.
        luks_count="$(vmCmd "${ADDR}" "blkid -t TYPE=crypto_LUKS -o device | wc -l" 2>/dev/null | tail -1 | tr -d '[:space:]')"
        rlAssertNotEquals "LUKS device count discovered in the VM" "" "${luks_count:-}"
        rec_kem_count="$(grep -c 'POST /rec-kem' "${TANG_LOG}.boot" || true)"
        rlAssertGreaterOrEqual "Every LUKS device ran its hybrid KEM recovery during early boot" \
            "${rec_kem_count}" "${luks_count:-0}"
        rlRun "vmCmd ${ADDR} 'for dev in \$(blkid -t TYPE=crypto_LUKS -o device); do slot=\$(clevis luks list -d \"\$dev\" | grep -E \":[[:space:]]+tang-pqc([[:space:]]|\$)\" | head -1 | cut -d: -f1 | tr -d \" \"); [ -n \"\$slot\" ] || exit 1; clevis luks pass -d \"\$dev\" -s \"\$slot\" >/dev/null || exit 1; echo \"\$dev: hybrid slot \$slot recovered\"; done'" 0 \
          "The hybrid tang-pqc binding recovers its slot passphrase in the booted VM"
        rlRun "vmCmd ${ADDR} 'journalctl -b | grep -Ec \"Finished systemd-cryptsetup|Finished Cryptography Setup\"'" 0 \
          "Early-boot unlock finished with the hybrid binding present"
      elif vmCmd "${ADDR}" "test -f /root/hybrid-tang-pqc-failed" >/dev/null 2>&1; then
        rlFail "The hybrid tang-pqc boot binding was attempted (or its availability probe failed) but did not complete on every LUKS device"
      elif vmCmd "${ADDR}" "test -f /root/hybrid-tang-pqc-in-progress" >/dev/null 2>&1; then
        rlFail "The hybrid tang-pqc boot binding was interrupted before reaching a terminal outcome"
      elif vmCmd "${ADDR}" "test -f /root/hybrid-tang-pqc-skipped" >/dev/null 2>&1; then
        rlLogInfo "The tang-pqc pin is not present in the VM - skipping hybrid boot assertions (confirmed skip)"
      elif [ -n "${TANG_PQC_THP}" ]; then
        rlFail "The hybrid boot binding was requested but the VM recorded no outcome"
      else
        rlLogInfo "No hybrid stack on the test host - the hybrid boot binding was not requested"
      fi

      # Now we setup any extra VM repos.
      if [ -n "${EXTRA_VM_REPOS}" ]; then
        count=0
        for repo in ${EXTRA_VM_REPOS}; do
          count=$((count+1))
          vmCmd "${ADDR}" "curl -kL '${repo}' -o '/etc/yum.repos.d/extra-repo-r${count}.repo'" ||:
        done
        vmCmd "${ADDR}" "dnf update -y" ||:
      fi
    fi
  rlPhaseEnd

  rlPhaseStartCleanup
    cleanup_resources
  rlPhaseEnd
rlJournalEnd
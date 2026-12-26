#!/bin/bash
# Work on a private build copy. Keep DeviceHub's pinned checkout and verification intact.
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root/.build/devicehub"
python3 BuildSupport/bootstrap_idevice.py
out="$PWD/../glide-pairing"
mkdir -p "$out"/{Rust,Vendor}
cp -R Scripts BuildSupport "$out/"
rsync -ac --delete --exclude=.git Vendor/idevice/ "$out/Vendor/idevice/"
cp -R Rust/{Cargo.toml,Cargo.lock,DeviceHubFFI} "$out/Rust/"
cd "$out"
# Backport only the optional iOS pairing mode from mh-mobile/idevice
# 89cdb2409643deabab99999286b4c4d091c7c068. Keep DeviceHub persistence.
patch --batch --forward -F 0 -p1 < "$project_root/Patches/idevice-same-device.patch"
cp "$project_root/Patches/local-pairing.rs" Rust/DeviceHubFFI/src/
python3 - "$project_root" <<'PY'
import hashlib
import re
import ssl
import json
from pathlib import Path
import subprocess
import sys

project = Path(sys.argv[1])
# Embed only the pinned public Apple Root CA from macOS for gs.apple.com.
roots = subprocess.check_output([
    '/usr/bin/security', 'find-certificate', '-a', '-c', 'Apple Root CA', '-p',
    '/System/Library/Keychains/SystemRootCertificates.keychain',
], text=True)
for pem in re.findall(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', roots, re.S):
    der = ssl.PEM_cert_to_DER_cert(pem)
    if hashlib.sha256(der).hexdigest() == 'b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024':
        Path('Vendor/idevice/idevice/src/apple-root.der').write_bytes(der)
        break
else:
    raise SystemExit('Pinned Apple Root CA missing from macOS system roots.')

lock = Path('Rust/Cargo.lock')
lock_spec = json.loads((project / 'dependencies.json').read_text())['deviceHub']['rustLockPatch']
lock_patch = project / lock_spec['path']
if hashlib.sha256(lock.read_bytes()).hexdigest() != lock_spec['before']:
    raise SystemExit('Pinned Device Hub Cargo.lock checksum differs.')
if hashlib.sha256(lock_patch.read_bytes()).hexdigest() != lock_spec['sha256']:
    raise SystemExit('Device Hub Cargo.lock patch checksum differs.')
subprocess.run(['patch', '--batch', '--forward', '-F', '0', str(lock), str(lock_patch)], check=True)
if hashlib.sha256(lock.read_bytes()).hexdigest() != lock_spec['after']:
    raise SystemExit('Patched Device Hub Cargo.lock checksum differs.')

def patch(path, changes):
    p = Path(path)
    s = p.read_text()
    for before,after in changes:
        assert s.count(before)==1, before
        s = s.replace(before,after)
    p.write_text(s)
patch('Vendor/idevice/idevice/Cargo.toml', [
('rsa = { version = "0.9", optional = true, features = ["sha2"] }',
 'rsa = { version = "0.9", optional = true, features = ["sha2"] }\nrand_core = { version = "0.6", optional = true, features = ["getrandom"] }'),
('  "dep:sha2",\n  "dep:rsa",\n]\nrestore = [', '  "dep:sha2",\n  "dep:rand_core",\n]\nrestore = [')])
# Remote pairing uses Ed25519. Import its signing trait and the OS RNG directly.
patch('Vendor/idevice/idevice/src/remote_pairing/mod.rs', [
# Preserve the existing rejection category only for a well-formed M4
# authentication error. All other invalid completions remain ambiguous.
('''    if tlv::contains_component(&entries, tlv::PairingDataComponentType::ErrorResponse) {
        return Err(RemotePairingError::PairVerifyCompletionFailed.into());
    }''', '''    if tlv::contains_component(&entries, tlv::PairingDataComponentType::ErrorResponse) {
        if entries.len() == 2
            && entries.iter().any(|e| e.tlv_type == tlv::PairingDataComponentType::State && e.data.as_slice() == [4])
            && entries.iter().any(|e| e.tlv_type == tlv::PairingDataComponentType::ErrorResponse && e.data.as_slice() == [2])
        {
            return Err(RemotePairingError::PairVerifyFailed.into());
        }
        return Err(RemotePairingError::PairVerifyCompletionFailed.into());
    }'''),
('''IdeviceError::RemotePairing(RemotePairingError::PairVerifyCompletionFailed)
        ));
    }

    #[test]
    fn pair_verify_rejects_every_other_m4_state''', '''IdeviceError::RemotePairing(RemotePairingError::PairVerifyFailed)
        ));
    }

    #[test]
    fn pair_verify_rejects_every_other_m4_state'''),
('use ed25519_dalek::{Signature, VerifyingKey};', 'use ed25519_dalek::{Signature, Signer, VerifyingKey};'),
('use rsa::{rand_core::OsRng, signature::SignerMut};', 'use rand_core::OsRng;')])
patch('Vendor/idevice/idevice/src/remote_pairing/rp_pairing_file.rs', [
('use rsa::rand_core::OsRng;', 'use rand_core::OsRng;')])
patch('Vendor/idevice/idevice/src/remote_pairing/responder.rs', [
('use rsa::signature::SignerMut as _;', 'use ed25519_dalek::Signer as _;'),
])
# iOS 27 rejects listapps with NSCocoaError 4865 if these keys are
# omitted. Name lookup needs neither container access nor container metadata.
patch('Vendor/idevice/idevice/src/services/core_device/app_service.rs', [
('            "includeDefaultApps": default_apps,',
 '            "includeDefaultApps": default_apps,\n'
 '            "requireContainerAccess": false,\n'
 '            "includeAppGroupIdentifiers": false,\n'
 '            "includeContainerPaths": false,')])
# Preserve the shorter holds used by the input latency changes.
patch('Vendor/idevice/idevice/src/services/core_device/hid.rs', [
('crate::time::sleep(std::time::Duration::from_millis(50)).await;',
 'crate::time::sleep(std::time::Duration::from_millis(34)).await;')])
patch('Rust/DeviceHubFFI/src/protocol.rs',[
('tokio::time::sleep(INPUT_TAP_HOLD).await;',
 'tokio::time::sleep(Duration::from_millis(8)).await;'),
('    let (stream, _) = listener.accept().await.map_err(|_| {', '''    #[path = "local-pairing.rs"]
    mod local_pairing;
    let stream = loop {
        let (candidate, _) = listener.accept().await.map_err(|_| {'''),
('    emitter.phase(DhConnectionPhase::Pairing, DhSessionState::Running)?;', '''        if local_pairing::permitted(&candidate) { break candidate; }
    };
    drop(listener);
    emitter.phase(DhConnectionPhase::Pairing, DhSessionState::Running)?;'''),
('        alt_irk: *operation.controller.alternate_irk,','''        alt_irk: *operation.controller.alternate_irk,
        allows_pinless_pairing: true,'''),
('    let pin_emitter = emitter.clone();',''),
('''            move |pin| {
                let pin_emitter = pin_emitter.clone();
                async move {
                    pin_emitter
                        .pairing_code(pin)
                        .map_err(event_failure_as_idevice)
                }
            },''','''            |_| async { Ok(()) },''')])
# Record only the last completed setup milestone on this host instance.
patch('Vendor/idevice/idevice/src/remote_pairing/responder.rs', [
('''    if let Some(err) = entries.iter().find(|e| e.tlv_type == Tt::ErrorResponse) {
        return Err(IdeviceError::UnexpectedResponse(format!(
            "device returned pairing error: {:?}",
            err.data
        )));''',
 '''    if entries.iter().any(|e| e.tlv_type == Tt::ErrorResponse) {
        return Err(RemotePairingError::PairingRejected(String::new()).into());'''),
('    inner: R,\n    host_info: PairableHostInfo,', '''    inner: R,
    pub setup_stage: &'static str,
    host_info: PairableHostInfo,'''),
('            sequence_number: 0,', '''            sequence_number: 0,
            setup_stage: "pair_setup",'''),
('        let m3 = self.recv_pairing_tlv().await?;', '''        self.setup_stage = "pair_setup_sent";
        let m3 = self.recv_pairing_tlv().await?;
        self.setup_stage = "pair_setup_received";'''),
('        let m5 = self.recv_pairing_tlv().await?;', '''        self.setup_stage = "pair_setup_identity";
        let m5 = self.recv_pairing_tlv().await?;'''),
('        persist_pairing_around_m6(&verified_peer,', '''        self.setup_stage = "pair_setup_saving";
        persist_pairing_around_m6(&verified_peer,''')])
patch('Rust/DeviceHubFFI/src/protocol.rs', [
('use std::{\n    collections::', '''#[path = "pair-setup.rs"]
mod setup;

use std::{\n    collections::'''),
('    let persist_gate = persistence.clone();', '''    let persist_gate = persistence.clone();
    // The responder wraps every save error as PairRecordPersistenceFailed.
    // Keep the first bounded cause locally, never any peer data or raw error.
    let save_error = std::sync::Arc::new(std::sync::OnceLock::new());
    let save_detail = save_error.clone();'''),
('                let persist_gate = persist_gate.clone();', '''                let persist_gate = persist_gate.clone();
                let detail = save_detail.clone();'''),
('PeerRecord::from_verified(&peer).map_err(validation_as_idevice)?;',
 '''PeerRecord::from_verified(&peer).map_err(|error| {
                            let _ = detail.set("pair_setup_record");
                            validation_as_idevice(error)
                        })?;'''),
('''                        .map_err(|_| {
                            idevice::IdeviceError::RemotePairing(
                            idevice::remote_pairing::errors::RemotePairingError::
                                PairRecordPersistenceFailed,
                        )
                        })?''',
 '''                        .map_err(|_| {
                            let _ = detail.set("pair_setup_saveDeadline");
                            idevice::IdeviceError::RemotePairing(
                                RemotePairingError::PairRecordPersistenceFailed,
                            )
                        })?
                        .inspect_err(|_| {
                            let _ = detail.set(match kind {
                                DhEventKind::PairRecordProvisional => "pair_setup_provisionalBridge",
                                _ => "pair_setup_commitBridge",
                            });
                        })'''),
('    stage(\n        PAIR_SETUP_TIMEOUT,\n        PublicFailure::new(\n            "pair_setup_failed",\n            "pair_setup",\n            false,\n            "The authenticated Pair Setup exchange failed.",\n        ),',
 '''    let result = tokio::time::timeout(
        PAIR_SETUP_TIMEOUT,'''),
('''    .await?;

    emitter.phase(DhConnectionPhase::Ready, DhSessionState::Completed)''',
 '''    .await;
    match result {
        Ok(Ok(_)) => {}
        Ok(Err(error)) => {
            let mut failure = setup::failure(Some(error), host.setup_stage);
            if failure.code == "pair_setup_storage" {
                if let Some(&cause) = save_error.get() {
                    failure.code = cause;
                }
            }
            return Err(failure);
        }
        Err(_) => return Err(setup::failure(None, host.setup_stage)),
    }

    emitter.phase(DhConnectionPhase::Ready, DhSessionState::Completed)''')])
# The dependency in this build directory is the verified snapshot with the change above.
p=Path('Scripts/build-protocol-xcframework.sh')
s=p.read_text().replace('python3 "$REPOSITORY_ROOT/BuildSupport/bootstrap_idevice.py"','')
p.write_text(s)
PY
cat "$project_root/Patches/clipboard.rs" >> Vendor/idevice/idevice/src/services/core_device/pasteboard_service.rs
cp "$project_root/Patches/foreground.rs" Rust/DeviceHubFFI/src/
patch --batch --forward -F 0 -p1 < "$project_root/Patches/control-loop.patch"
python3 ../../Scripts/enable-quick-launch.py
cp "$project_root/Patches/cellular-restart.rs" Rust/DeviceHubFFI/src/
patch --batch --forward -F 0 -p1 < "$project_root/Patches/cellular-restart.patch"
# Backport iOS 27 Cryptex1 support only in the disposable build tree.
mkdir -p Vendor/idevice/idevice/src/services/cryptexd
patch --batch --forward -F 0 -p1 < "$project_root/Patches/idevice-cryptex.patch"
cp -R "$project_root/Patches/Context" Rust/
python3 - <<'PYTHON'
from pathlib import Path
manifest = Path('Rust/DeviceHubFFI/Cargo.toml')
text = manifest.read_text()
assert text.count('[dependencies]') == 1
manifest.write_text(text.replace('[dependencies]', '[dependencies]\nictl-ax = { path = "../Context" }'))
PYTHON
patch --batch --forward -F 0 -p1 < "$project_root/Patches/context-lock.patch"
cp "$project_root/Patches/pair-setup.rs" "$project_root/Patches/phone-ddi.rs" Rust/DeviceHubFFI/src/
echo "void skyphone_pairing_validator(int (*check)(int));" >> Rust/DeviceHubFFI/include/device_hub_ffi.h
python3 "$project_root/Scripts/enable-device-trust.py"
bash Scripts/build-protocol-xcframework.sh
rsync -a Rust/Artifacts/DeviceHubFFI.xcframework/ ../devicehub/Rust/Artifacts/DeviceHubFFI.xcframework/

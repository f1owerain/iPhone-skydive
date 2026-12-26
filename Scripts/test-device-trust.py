"""Offline contract checks for the Swift / C / Rust Wi-Fi trust boundary.

Does not contact a device, build a binary, open a network service or sign an IPA.
The Swift routing fixture and native unit tests exercise the implementations.
"""
from pathlib import Path
import hashlib
import json
import plistlib
import re
import runpy
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "Examples/CellUseDemo"
DEP = ROOT / ".build/devicehub"
ROUTING = ROOT / "Runtime/Sources/PhoneProbeRouting"
STAGES = {
    11: "device_trust_store", 12: "device_trust_identity",
    13: "device_sync_failed", 14: "device_trust_session",
    15: "device_developer_service", 16: "device_developer_timeout",
    17: "device_sync_denied", 18: "device_sync_refused",
    19: "device_sync_unreachable", 20: "device_sync_timeout",
    21: "device_sync_changed",
}
NATIVE = (ROOT / "Patches/device-trust.rs").read_text("utf8")
ROUTER = (ROUTING / "RoutedNativeClient.swift").read_text("utf8")
TRUST = (APP / "DeviceTrust.swift").read_text("utf8")
DIAGNOSTIC = (APP / "NetworkDiagnosticsView.swift").read_text("utf8")
ENROLL = (ROOT / "Tools/DeviceTrust/enroll.py").read_text("utf8")
PATCH = (ROOT / "Patches/devicehub-media-diagnostics.patch").read_text("utf8")
FIXTURES = (ROOT / "Scripts/test-direct-route.sh").read_text("utf8")

class Contracts(unittest.TestCase):
    def test_identity_storage_and_versions(self):
        builds = set()
        for name in ("Config/Info.plist","Config/Activity.plist","Templates/EmbeddedTunnel/Info.plist"):
            builds.add(plistlib.loads((ROOT / name).read_bytes())["CFBundleVersion"])
        self.assertEqual(builds, {re.search(r'^BUILD = "([0-9]+)"', ENROLL, re.M).group(1)})
        self.assertIn("kSecAttrAccessibleWhenUnlockedThisDeviceOnly", TRUST)
        self.assertIn(".dedicated-wifi.v1", TRUST)
        self.assertIn("skydive.deviceTrust.enrolled", TRUST)
        for phrase in ("Skydive-USB-v1|", "SkydiveSetup-v1", "request.json", "response.json"):
            self.assertIn(phrase, ENROLL)
            self.assertIn(phrase, TRUST)
        self.assertIn("DhPairingCompletion::Committed", NATIVE)
        self.assertIn("id.as_string() != Some(expected)", NATIVE)
        self.assertIn("if !tls || port == 0", NATIVE)

    def test_error_vocabulary_and_guidance(self):
        native = {int(k):v for k,v in re.findall(r'(\d+) => "(device_\w+)"', NATIVE)}
        self.assertEqual(native, STAGES)
        stages = dict(re.findall(r'case (\w+) = "(device_\w+)"', ROUTER))
        codes = {int(n):case for case,n in re.findall(r'case \.(\w+): (\d+)\n', ROUTER)}
        self.assertEqual({k:stages[v] for k,v in codes.items()}, STAGES)
        self.assertEqual(len(stages), len(STAGES))
        self.assertEqual(set(re.findall(r'^\+\s+"(device_\w+)",', PATCH, re.M)) & set(STAGES.values()),
                         set(STAGES.values()))
        for key, name in codes.items():
            self.assertEqual(DIAGNOSTIC.count("case ." + name + ":"), 2)
            self.assertIn('stage:"'+STAGES[key]+'"', FIXTURES)
            if key in (13,17,18,19,20,21):
                message = DIAGNOSTIC.split("case ." + name + ":")[-1].strip().splitlines()[0]
                self.assertNotIn("配对验证失败", message)
        home = (APP/"GlideHome.swift").read_text("utf8")
        self.assertIn("checkpoint?.deviceTrustCode", home)
        self.assertIn("model.failedPhoneCheck?.route.checkpoint.deviceTrustCode", home)
        setup = (APP/"PhoneSetup.swift").read_text("utf8")
        self.assertIn("checkpoint.guidance", setup)
        self.assertEqual(setup.count("if await showDedicatedFailure(justPaired:"), 2)
        self.assertIn("fail(hint, settings: checkpoint == .syncDenied)", setup)

    def test_denied_session_keeps_the_original_failure(self):
        record = ROUTER.split("func record(_ operation:",1)[1].split("value.events.append",1)[0]
        self.assertLess(record.index("stoppedTrust.contains(target)"), record.index("sequence += 1"))
        stop = record.split("if let target, dedicated != nil, !pending {",1)[1].split('if let target, operation != "session"',1)[0]
        for requirement in ('stoppedTrust.insert(target)', 'verified[target] = nil',
                            'if operation == "session" { checks[target] = (sequence, "failed") }'):
            self.assertIn(requirement, stop)
        self.assertIn("dedicated ?? .sessionFailed", record)
        self.assertIn("reopened refused session", FIXTURES)
        self.assertIn("reverified refused session", FIXTURES)
        self.assertIn("exhausted retry accepted", FIXTURES)
        continuity = (ROOT/"Scripts/test-vpn-continuity.sh").read_text("utf8")
        self.assertIn("!denied.disconnected && denied.checks == 0 && denied.submitted == 0", continuity)

    def test_conservative_retry_and_scopes(self):
        transient = set(re.findall(r'case \("(device_\w+)","remote_pairing_connect_failed"\): return', ROUTER))
        self.assertEqual(transient, {STAGES[19],STAGES[20]})
        self.assertIn("matches!(stage, 19 | 20)", NATIVE)
        self.assertIn("ErrorKind::PermissionDenied => 17", NATIVE)
        self.assertIn("ErrorKind::ConnectionRefused => 18", NATIVE)
        self.assertIn("stoppedTrust.insert(target)", ROUTER)
        self.assertIn("tried.count < 4", ROUTER)
        self.assertIn("!Task.isCancelled", ROUTER)
        self.assertIn("guard error.retryable else { return nil }", ROUTER)
        self.assertIn("VPNRouteCheck.isOnWiFi(ip, scope: scope)", TRUST)
        self.assertIn("Data(peer.peerBytes) == ip", TRUST)
        self.assertIn("VPNRouteCheck.status(for: peer) == .tunnel", TRUST)
        self.assertIn("if DeviceTrust.enabled { return VPNRouteCheck.isOnWiFi", (APP/"ProbeModel.swift").read_text("utf8"))
        addresses = (ROUTING / "VPNRouteCheck.swift").read_text("utf8")
        self.assertIn('wifiOnly && String(cString: item.ifa_name) != "en0"', addresses)
        self.assertIn("LocalServiceAddress.matches(bytes, scope: scope", addresses)
        self.assertIn("scope_id: self.scope", NATIVE)
        self.assertIn("SocketAddr::V6(v6) => v6.scope_id()", NATIVE)
        self.assertIn("addr: self.address, scope_id: self.scope", NATIVE)
        self.assertIn("scope == 0 || (zone != 0 && zone != scope)", NATIVE)
        self.assertIn("v6.to_ipv4_mapped().is_none()", NATIVE)
        self.assertIn("tcp", (ROOT / "Scripts/enable-device-trust.py").read_text("utf8"))
        self.assertNotIn("startVPNTunnel", TRUST)
        self.assertNotIn("stopVPNTunnel", TRUST)

    @unittest.skipUnless((DEP/"Vendor/idevice/idevice/src/sni.rs").is_file(), "pinned dependency not prepared")
    def test_disposable_overlay(self):
        pinned = json.loads((ROOT/"dependencies.json").read_text("utf8"))["deviceHub"]["probePatch"]
        self.assertEqual(hashlib.sha256((ROOT/pinned["path"]).read_bytes()).hexdigest(), pinned["sha256"])
        boundary = "Packages/DeviceHubKit/Sources/DeviceHubTransport/NativeSessionBoundary.swift"
        self.assertEqual(hashlib.sha256((DEP/boundary).read_bytes()).hexdigest(),pinned["files"][boundary]["after"])
        provider = (DEP/"Vendor/idevice/idevice/src/provider.rs").read_text("utf8")
        self.assertIn("SocketAddrV6::new(ipv6, port, 0, scope_id)",provider)
        self.assertIn("TcpStream::connect(socket_addr).await?",provider)
        self.assertIn("Socket(#[from] io::Error)",(DEP/"Vendor/idevice/idevice/src/lib.rs").read_text("utf8"))
        patch = runpy.run_path(str(ROOT/"Scripts/enable-device-trust.py"))["enable"]
        with tempfile.TemporaryDirectory() as tmp:
            copy = Path(tmp)
            for file in ["Vendor/idevice/idevice/src/sni.rs", "Rust/DeviceHubFFI/src/protocol.rs",
                         "Rust/DeviceHubFFI/Cargo.toml","Rust/DeviceHubFFI/include/device_hub_ffi.h"]:
                (copy/file).parent.mkdir(parents=True,exist_ok=True)
                shutil.copyfile(DEP/file,copy/file)
            patch(copy)
            header = (copy/"Rust/DeviceHubFFI/include/device_hub_ffi.h").read_text("utf8")
            self.assertIn("(*read_trust)(const uint8_t *, size_t, uint32_t, const uint8_t *, size_t, uint8_t *, size_t)",header)
            self.assertIn("fn(*const u8, usize, u32, *const u8, usize, *mut u8, usize) -> i32", NATIVE)
            self.assertIn("_ count: Int, _ scope: UInt32", TRUST)
            self.assertEqual((copy/"Rust/DeviceHubFFI/src/device_trust.rs").read_text("utf8"),NATIVE)
            protocol = (copy/"Rust/DeviceHubFFI/src/protocol.rs").read_text("utf8")
            self.assertLess(protocol.index("rsd_snapshot(&handshake"),protocol.index("device_trust::checked()"))
            self.assertLess(protocol.index("device_trust::checked()"),protocol.index("emitter.rsd_ready(snapshot)"))
            verifier = (copy/"Vendor/idevice/idevice/src/sni.rs").read_text("utf8")
            self.assertIn("_end_entity.as_ref() != self.pinned.as_ref()",verifier)
            for ver in ("12","13"):
                self.assertIn("self.inner.verify_tls"+ver+"_signature",verifier)
            self.assertNotIn("HandshakeSignatureValid::assertion()",verifier)

if __name__ == "__main__":
    unittest.main()

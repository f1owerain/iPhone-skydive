"""Apply the dedicated Wi-Fi development transport to the disposable build."""
from pathlib import Path
import shutil

def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError("Unexpected pinned dependency: " + old[:65])
    return text.replace(old, new)

def enable(root):
    vendor = root / 'Vendor/idevice/idevice'
    ffi = root / 'Rust/DeviceHubFFI'
    src = ffi / 'src'
    manifest = ffi / 'Cargo.toml'
    m = once(manifest.read_text(), 'features = ["ring", "remote_pairing",',
             'features = ["ring", "tcp", "core_device_proxy", "remote_pairing",')
    # DeviceHub's original RP path continues to use its existing TLS-PSK channel.
    # The added services require the leaf bound by USB and the real handshake signature.
    tls = vendor / 'src/sni.rs'
    t = tls.read_text()
    t = once(t, '    inner: Arc<WebPkiServerVerifier>,',
             "    inner: Arc<WebPkiServerVerifier>,\n    pinned: CertificateDer<'static>,")
    t = once(t, 'pub fn new(inner: Arc<WebPkiServerVerifier>) -> Self {\n        Self { inner }',
             "pub fn new(inner: Arc<WebPkiServerVerifier>, pinned: CertificateDer<'static>) -> Self {\n        Self { inner, pinned }")
    t = once(t, '        Ok(ServerCertVerified::assertion())', '''        if _end_entity.as_ref() != self.pinned.as_ref() {
            return Err(rustls::Error::General("Dedicated device certificate mismatch".to_string()));
        }
        Ok(ServerCertVerified::assertion())''')
    for v in ['12', '13']:
        start = t.index('    fn verify_tls' + v + '_signature(')
        end = t.index('\n    }', start)
        t = t[:start] + once(t[start:end], 'Ok(HandshakeSignatureValid::assertion())',
            'self.inner.verify_tls' + v + '_signature(_message, _cert, _dss)') + t[end:]
    t = once(t, 'NoServerNameVerification::new(inner)', 'NoServerNameVerification::new(inner, pairing_file.device_certificate.clone())')
    t = once(t, 'private_key)\n        .unwrap();', 'private_key)?;')
    t = t.replace('NoServerNameVerification','PairedDeviceVerifier')
    assert 'HandshakeSignatureValid::assertion()' not in t
    p = src / 'protocol.rs'
    s = p.read_text()
    s = once(s, 'async fn run_remote(', '#[path = "device_trust.rs"]\nmod device_trust;\n\nasync fn run_remote(')
    s = once(s, '    let stream = stage(\n        remote_connect_timeout(&operation.mode),',
    '''    let dedicated = device_trust::selection(&operation)?;
    let independent = dedicated.is_some();
    let (tunnel_info, raw_stream): (_, Box<dyn idevice::ReadWrite>) = if let Some(trust) = dedicated {
        let tunnel = trust.open(&operation.target.device_id).await?;
        (tunnel.info.clone(), tunnel.into_inner())
    } else {
    let stream = stage(
        remote_connect_timeout(&operation.mode),''')
    a = s.index('    let client_ip = parse_tunnel_ip(&tunnel.info.client_address)?;')
    b = s.index('    let raw_stream = tunnel.into_inner();', a)
    s = s[:a] + '''        (tunnel.info.clone(), Box::new(tunnel.into_inner()))
    };
''' + s[a:b].replace('tunnel.info.', 'tunnel_info.') + s[b+len('    let raw_stream = tunnel.into_inner();'):]
    s = once(s, '''    emitter.phase(
        DhConnectionPhase::DiscoveringServices,
        DhSessionState::Connected,
    )?;''','''    if !independent {
        emitter.phase(DhConnectionPhase::DiscoveringServices, DhSessionState::Connected)?;
    }''')
    s = once(s, '''    let snapshot = rsd_snapshot(&handshake, &operation.target)?;
    emitter.rsd_ready(snapshot)?;''','''    let snapshot = rsd_snapshot(&handshake, &operation.target).map_err(|failure| {
        if independent { device_trust::bad_identity() } else { failure }
    })?;
    if independent {
        // No pairing promotions. Verify the pinned service and the stored target on
        // both discovery and opening, before exposing either readiness or commands.
        emitter.authenticated()?;
        device_trust::checked();
        if complete_pair_verify_discovery(&operation.mode, &emitter)? {
            let _ = adapter.close().await;
            return Ok(());
        }
        emitter.phase(DhConnectionPhase::OpeningTunnel, DhSessionState::Connected)?;
        emitter.phase(DhConnectionPhase::DiscoveringServices, DhSessionState::Connected)?;
    }
    emitter.rsd_ready(snapshot)?;''')
    h = ffi / 'include/device_hub_ffi.h'
    with h.open('a') as f:
        f.write("""
void skydive_install_device_trust(
  int32_t (*read_trust)(const uint8_t *, size_t, uint32_t, const uint8_t *, size_t, uint8_t *, size_t),
  void (*report_trust)(int32_t));
""")
    shutil.copyfile(Path(__file__).resolve().parents[1] / 'Patches/device-trust.rs', src / 'device_trust.rs')
    for path, body in [(manifest,m), (tls,t), (p,s)]:
        path.write_text(body)

if __name__ == '__main__':
    enable(Path.cwd())

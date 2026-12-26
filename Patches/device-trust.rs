// Dedicated, user-approved development pairing for this phone. No host record imports.
// All service connections use the same paired device's pinned TLS certificate.
use super::{DhPairingCompletion, PublicFailure, RemoteOperation};
use idevice::{
    IdeviceService, ReadWrite, core_device_proxy::CoreDeviceProxy, lockdown::LockdownClient,
    pairing_file::PairingFile, provider::{IdeviceProvider, TcpProvider}, tunnel::CdTunnel,
};
use std::{net::{IpAddr, Ipv4Addr}, sync::OnceLock, time::Duration};
use zeroize::{Zeroize, Zeroizing};

type ReadTrust = extern "C" fn(*const u8, usize, *const u8, usize, *mut u8, usize) -> i32;
type Report = extern "C" fn(i32);
static BRIDGE: OnceLock<(ReadTrust, Report)> = OnceLock::new();

/// Install app-local callbacks. No pairing data is stored in this registry.
#[unsafe(no_mangle)]
pub extern "C" fn skydive_install_device_trust(read: ReadTrust, report: Report) {
    let _ = BRIDGE.set((read, report));
}

fn status(code: i32) {
    if let Some((_, report)) = BRIDGE.get() { report(code) }
}

fn denied(stage: i32) -> PublicFailure {
    status(stage);
    PublicFailure::new("pair_verify_failed", "pair_verify_protocol", false,
                       "The approved on-device development connection is unavailable.")
}

pub(super) struct Dedicated {
    address: Ipv4Addr,
    record: PairingFile,
}
impl Drop for Dedicated {
    fn drop(&mut self) { self.record.host_private_key.zeroize(); }
}

pub(super) fn selection(op: &RemoteOperation) -> Result<Option<Dedicated>, PublicFailure> {
    let Some((read, _)) = BRIDGE.get() else { return Ok(None) };
    let IpAddr::V4(address) = op.service.endpoint.ip() else { return Ok(None) };
    if address.is_loopback() || address.is_unspecified() || address.is_multicast() {
        return Ok(None)
    }
    let id = op.target.device_id.as_bytes();
    let mut raw = Zeroizing::new(vec![0_u8; 16384]);
    let ip = address.octets();
    let count = read(ip.as_ptr(), ip.len(), id.as_ptr(), id.len(), raw.as_mut_ptr(), raw.len());
    if count == 0 { return Ok(None) }
    if count < 0 || count as usize > raw.len()
        || !matches!(op.target.completion, DhPairingCompletion::Committed) {
        return Err(denied(if count == -2 { 12 } else { 11 }));
    }
    // A length-prefixed, bounded record assembled in RAM from this app's keychain.
    let mut fields = &raw[..count as usize];
    let mut field = || -> Option<Vec<u8>> {
        let len = usize::from(u16::from_be_bytes(fields.get(..2)?.try_into().ok()?));
        if len == 0 || len > 4096 { return None }
        let item = fields.get(2..2+len)?.to_vec();
        fields = &fields[2+len..];
        Some(item)
    };
    let mut uuid = || field().and_then(|b| String::from_utf8(b).ok())
        .filter(|s| s.len()==36 && uuid::Uuid::parse_str(s).is_ok());
    let host_id = uuid().ok_or_else(|| denied(11))?;
    let system_buid = uuid().ok_or_else(|| denied(11))?;
    let record = PairingFile {
        host_id, system_buid,
        root_certificate: field().ok_or_else(|| denied(11))?.into(),
        device_certificate: field().ok_or_else(|| denied(11))?.into(),
        host_certificate: field().ok_or_else(|| denied(11))?.into(),
        host_private_key: field().ok_or_else(|| denied(11))?,
        root_private_key: vec![], escrow_bag: None, wifi_mac_address: String::new(), udid: None,
    };
    let out = Dedicated { address, record };
    if !fields.is_empty() { return Err(denied(11)) }
    Ok(Some(out))
}

impl Dedicated {
    pub(super) async fn open(&self, expected: &str) -> Result<CdTunnel<Box<dyn ReadWrite>>, PublicFailure> {
        // Bound the entire connection. No generic user-supplied port or host is accepted.
        tokio::time::timeout(Duration::from_millis(3500), self.establish(expected)).await
            .map_err(|_| denied(16))?
    }

    async fn establish(&self, expected: &str) -> Result<CdTunnel<Box<dyn ReadWrite>>, PublicFailure> {
        let mut provider = TcpProvider {
            addr: IpAddr::V4(self.address), scope_id: None,
            label: "Skydive".into(), pairing_file: self.record.clone(),
        };
        // The provider only opens a TCP stream. Supply the key exclusively to the two TLS sessions.
        provider.pairing_file.host_private_key.zeroize();
        let mut session = LockdownClient::connect(&provider).await.map_err(|_| denied(13))?;
        let legacy = session.start_session(&self.record).await.map_err(|_| denied(14))?;
        let id = session.get_value(Some("UniqueDeviceID"), None).await.map_err(|_| denied(14))?;
        if legacy || id.as_string() != Some(expected) { return Err(denied(12)); }
        let (port, tls) = session.start_service(CoreDeviceProxy::service_name()).await
            .map_err(|_| denied(15))?;
        if !tls || port == 0 { return Err(denied(15)); }
        let mut stream = provider.connect(port).await.map_err(|_| denied(15))?;
        stream.start_session(&self.record, false).await.map_err(|_| denied(14))?;
        let proxy = CoreDeviceProxy::new(stream).await.map_err(|_| denied(15))?;
        Ok(proxy.into_tunnel())
    }
}

pub(super) fn checked() { status(1); }
pub(super) fn bad_identity() -> PublicFailure { denied(12) }

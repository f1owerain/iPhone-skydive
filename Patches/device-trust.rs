// Dedicated, user-approved development pairing for this phone. No host record imports.
// All service connections use the same paired device's pinned TLS certificate.
use super::{DhPairingCompletion, PublicFailure, RemoteOperation};
use idevice::{
    IdeviceService, ReadWrite, core_device_proxy::CoreDeviceProxy, lockdown::LockdownClient,
    pairing_file::PairingFile, provider::{IdeviceProvider, TcpProvider}, tunnel::CdTunnel,
};
use std::{io::ErrorKind, net::{IpAddr, SocketAddr}, sync::OnceLock, time::Duration};
use zeroize::{Zeroize, Zeroizing};

type ReadTrust = extern "C" fn(*const u8, usize, u32, *const u8, usize, *mut u8, usize) -> i32;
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
    let label = match stage {
        11 => "device_trust_store",
        12 => "device_trust_identity",
        13 => "device_sync_failed",
        14 => "device_trust_session",
        15 => "device_developer_service",
        16 => "device_developer_timeout",
        17 => "device_sync_denied",
        18 => "device_sync_refused",
        19 => "device_sync_unreachable",
        20 => "device_sync_timeout",
        21 => "device_sync_changed",
        _ => "device_sync_failed",
    };
    let code = match stage {
        13 | 17..=21 => "remote_pairing_connect_failed",
        _ => "pair_verify_failed",
    };
    // Only address availability and the initial connect timeout are transient.
    PublicFailure::new(code, label, matches!(stage, 19 | 20),
                       "The approved on-device development connection is unavailable.")
}

fn sync_error(error: &idevice::IdeviceError) -> i32 {
    let idevice::IdeviceError::Socket(io) = error else { return 13 };
    match io.kind() {
        ErrorKind::PermissionDenied => 17,
        ErrorKind::ConnectionRefused => 18,
        ErrorKind::NetworkUnreachable | ErrorKind::HostUnreachable | ErrorKind::AddrNotAvailable => 19,
        ErrorKind::TimedOut => 20,
        _ => 13,
    }
}

fn checked_address(ip: IpAddr, scope: u32) -> Option<IpAddr> {
    if ip.is_loopback() || ip.is_unspecified() || ip.is_multicast() { return None }
    match ip {
        IpAddr::V4(v4) if scope == 0 && (1..224).contains(&v4.octets()[0]) => Some(ip),
        IpAddr::V6(v6) if v6.is_unicast_link_local() => {
            // Darwin may include the verified zone in bytes 2 and 3. The native
            // socket carries it separately. Never infer an absent scope.
            let mut bytes = v6.octets();
            let zone = u32::from(u16::from_be_bytes([bytes[2], bytes[3]]));
            if scope == 0 || (zone != 0 && zone != scope) { return None }
            bytes[2..4].fill(0);
            Some(IpAddr::V6(bytes.into()))
        }
        IpAddr::V6(v6) if scope == 0 && v6.to_ipv4_mapped().is_none() => Some(ip),
        _ => None,
    }
}

pub(super) struct Dedicated {
    address: IpAddr,
    scope: Option<u32>,
    record: PairingFile,
}
impl Drop for Dedicated {
    fn drop(&mut self) { self.record.host_private_key.zeroize(); }
}

pub(super) fn selection(op: &RemoteOperation) -> Result<Option<Dedicated>, PublicFailure> {
    let Some((read, _)) = BRIDGE.get() else { return Ok(None) };
    let endpoint = op.service.endpoint;
    let original = endpoint.ip();
    let scope = match endpoint {
        SocketAddr::V4(_) => 0,
        SocketAddr::V6(v6) => v6.scope_id(),
    };
    let id = op.target.device_id.as_bytes();
    let mut raw = Zeroizing::new(vec![0_u8; 16384]);
    let ip = match original {
        IpAddr::V4(v4) => v4.octets().to_vec(),
        IpAddr::V6(v6) => v6.octets().to_vec(),
    };
    let count = read(ip.as_ptr(), ip.len(), scope, id.as_ptr(), id.len(), raw.as_mut_ptr(), raw.len());
    if count == 0 { return Ok(None) }
    if count == -3 { return Err(denied(21)) }
    if count < 0 || count as usize > raw.len()
        || !matches!(op.target.completion, DhPairingCompletion::Committed) {
        return Err(denied(if count == -2 { 12 } else { 11 }));
    }
    let address = checked_address(original, scope).ok_or_else(|| denied(21))?;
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
    let out = Dedicated { address, scope: (scope != 0).then_some(scope), record };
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
            addr: self.address, scope_id: self.scope,
            label: "Skydive".into(), pairing_file: self.record.clone(),
        };
        // The provider only opens a TCP stream. Supply the key exclusively to the two TLS sessions.
        provider.pairing_file.host_private_key.zeroize();
        let mut session = tokio::time::timeout(Duration::from_millis(1200),
            LockdownClient::connect(&provider)).await.map_err(|_| denied(20))?
            .map_err(|error| denied(sync_error(&error)))?;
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

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserve_only_valid_local_scopes() {
        let v6: IpAddr = "fe80::1234".parse().unwrap();
        let zoned = "fe80:8::1234".parse().unwrap();
        assert_eq!(checked_address(v6, 8), Some(v6));
        assert_eq!(checked_address(zoned, 8), Some(v6));
        assert_eq!(checked_address(zoned, 7), None);
        assert_eq!(checked_address(v6, 0), None);
        for text in ["192.0.2.1", "2001:db8::1234"] {
            let ip = text.parse().unwrap();
            assert_eq!(checked_address(ip, 0), Some(ip));
            assert_eq!(checked_address(ip, 8), None);
        }
        for text in ["::", "::1", "127.0.0.1", "::ffff:192.0.2.1", "224.0.0.1", "ff02::1"] {
            assert_eq!(checked_address(text.parse().unwrap(), 0), None);
        }
    }
    #[test]
    fn only_pre_authentication_address_errors_allow_another_candidate() {
        for (kind, stage, retry) in [
            (ErrorKind::PermissionDenied, 17, false),
            (ErrorKind::ConnectionRefused, 18, false),
            (ErrorKind::ConnectionReset, 13, false),
            (ErrorKind::NetworkUnreachable, 19, true),
            (ErrorKind::AddrNotAvailable, 19, true),
            (ErrorKind::HostUnreachable, 19, true),
            (ErrorKind::TimedOut, 20, true),
        ] {
            assert_eq!(sync_error(&idevice::IdeviceError::Socket(kind.into())), stage);
            assert_eq!(denied(stage).retryable, retry);
        }
        for code in [11, 12, 14, 15, 16, 21] { assert!(!denied(code).retryable); }
    }
}

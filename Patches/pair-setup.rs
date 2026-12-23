// Keep untrusted errors and peer data inside the native boundary.
use super::{IdeviceError, PublicFailure, RemotePairingError};

pub(super) fn failure(error: Option<IdeviceError>, stage: &'static str) -> PublicFailure {
    use IdeviceError as E;
    use RemotePairingError as R;
    let code = match error {
        None | Some(E::Timeout) => "pair_setup_timeout",
        Some(E::Socket(e)) => match e.kind() {
            std::io::ErrorKind::TimedOut => "pair_setup_timeout",
            std::io::ErrorKind::UnexpectedEof
            | std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::ConnectionAborted
            | std::io::ErrorKind::BrokenPipe => "pair_setup_closed",
            _ => "pair_setup_socket",
        },
        Some(E::RemotePairing(R::SrpAuthFailed | R::PeerAuthenticationFailed)) => "pair_setup_auth",
        Some(E::RemotePairing(R::PairingRejected(_))) => "pair_setup_peer",
        Some(E::RemotePairing(R::PairRecordPersistenceFailed)) => "pair_setup_storage",
        Some(
            E::UnexpectedResponse(_)
            | E::RemotePairing(R::MalformedTlv | R::UnknownTlv(_) | R::PeerIdentityMalformed(_)),
        ) => "pair_setup_response",
        _ => "pair_setup_failed",
    };
    PublicFailure::new(
        code,
        stage,
        false,
        "The authenticated Pair Setup exchange failed.",
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn setup_categories_do_not_forward_payloads() {
        use std::io::{Error, ErrorKind};
        for (error, expected) in [
            (None, "timeout"),
            (Some(IdeviceError::Timeout), "timeout"),
            (
                Some(IdeviceError::Socket(Error::from(ErrorKind::UnexpectedEof))),
                "closed",
            ),
            (
                Some(IdeviceError::Socket(Error::from(ErrorKind::Other))),
                "socket",
            ),
            (
                Some(IdeviceError::UnexpectedResponse("private".into())),
                "response",
            ),
            (Some(RemotePairingError::SrpAuthFailed.into()), "auth"),
            (
                Some(RemotePairingError::PairingRejected("private".into()).into()),
                "peer",
            ),
            (
                Some(RemotePairingError::PairRecordPersistenceFailed.into()),
                "storage",
            ),
            (Some(RemotePairingError::PairVerifyFailed.into()), "failed"),
        ] {
            let f = failure(error, "pair_setup_sent");
            assert_eq!(f.code, format!("pair_setup_{expected}"));
            assert_eq!(f.stage, "pair_setup_sent");
            assert!(!f.message.contains("private"));
        }
    }
}

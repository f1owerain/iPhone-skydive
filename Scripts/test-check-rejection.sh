#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Test the production M4 validator from the disposable build with synthetic
# status replies. No credentials or phone connection needed.
set -euo pipefail
cd "$(dirname "$0")/.."
src=.build/glide-pairing/Vendor/idevice/idevice/src/remote_pairing
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$src/tlv.rs" "$tmp/"
{
cat <<'RS'
mod tlv;
mod errors {
    #[derive(Debug, PartialEq)]
    pub enum RemotePairingError {
        PairVerifyFailed, PairVerifyCompletionFailed, MalformedTlv, UnknownTlv(u8)
    }
}
use errors::RemotePairingError;
type IdeviceError = RemotePairingError;
RS
sed -n '/^fn validate_pair_verify_m4(/,/^}/p' "$src/mod.rs"
cat <<'RS'
fn main() {
    use RemotePairingError::*;
    assert_eq!(validate_pair_verify_m4(&[6,1,4]), Ok(()));
    for error in 0..=255 {
        let expected = if error == 2 { PairVerifyFailed } else { PairVerifyCompletionFailed };
        assert_eq!(validate_pair_verify_m4(&[6,1,4,7,1,error]), Err(expected));
    }
    for bytes in [&[6,1,3,7,1,2][..], &[7,1,2], &[6,1,4,6,1,4,7,1,2], &[6,1,4,7,1]] {
        let error = validate_pair_verify_m4(bytes).unwrap_err();
        assert_ne!(error, PairVerifyFailed);
    }
    println!("M4 success, authentication rejection, other statuses and malformed replies passed");
}
RS
} > "$tmp/main.rs"
rustup run 1.95.0 rustc --edition 2024 "$tmp/main.rs" -o "$tmp/test"
"$tmp/test"

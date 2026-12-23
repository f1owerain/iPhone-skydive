// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
mod phone_ddi {
    use super::*;
    use idevice::cryptexd::{self, Cryptex1Assets};
    use sha2::{Digest, Sha256};
    use std::sync::Mutex;

    // Reserve during discovery without authorizing unrelated connections.
    // Keep ownership after consumption until the Swift caller finishes.
    enum Consent { Reserved, Armed, Consumed }

    struct Request {
        token: u64,
        device: String,
        consent: Consent,
        stage: Stage,
    }

    static REQUEST: Mutex<Option<Request>> = Mutex::new(None);

    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_prepare_ddi(device: *const std::ffi::c_char) -> u64 {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(1);
        if device.is_null() { return 0; }
        // SAFETY: PhoneSetup supplies a borrowed NUL-terminated Swift string.
        let Ok(id) = unsafe { std::ffi::CStr::from_ptr(device) }.to_str() else { return 0 };
        let Ok(mut slot) = REQUEST.lock() else { return 0 };
        if id.is_empty() || slot.is_some() { return 0; }
        let token = NEXT.fetch_add(1, Ordering::Relaxed);
        if token == 0 { return 0; }
        *slot = Some(Request { token, device: id.to_owned(), consent: Consent::Reserved, stage: Stage::Connecting });
        token
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn skyphone_arm_ddi(token: u64) -> bool {
        let Ok(mut slot) = REQUEST.lock() else { return false };
        let Some(request) = slot.as_mut() else { return false };
        if request.token != token || !matches!(request.consent, Consent::Reserved) {
            return false;
        }
        request.consent = Consent::Armed;
        true
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn skyphone_finish_ddi(token: u64) {
        if let Ok(mut slot) = REQUEST.lock() {
            if slot.as_ref().is_some_and(|r| r.token == token) {
                *slot = None;
            }
        }
    }

    impl Request {
        fn pending(&self, id: &str) -> bool {
            self.device == id && matches!(self.consent, Consent::Armed)
        }
    }

    pub(super) fn pending(id: &str) -> bool {
        REQUEST.lock().is_ok_and(|slot| slot.as_ref().is_some_and(|r| r.pending(id)))
    }

    // Stable ABI shared with PreparationStep in GlideReconnect.swift.
    #[derive(Clone, Copy)]
    #[repr(u8)]
    pub(super) enum Stage {
        Connecting = 0, Checking, Download, Verify, Identifiers, Signing, Transfer, Confirm, Controls,
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn skyphone_ddi_stage(token: u64) -> u8 {
        REQUEST.lock().ok().and_then(|slot| slot.as_ref()
            .filter(|r| r.token == token).map(|r| r.stage as u8)).unwrap_or(0)
    }

    pub(super) fn report(token: u64, stage: Stage) {
        if let Ok(mut slot) = REQUEST.lock() {
            if let Some(request) = slot.as_mut().filter(|r| r.token == token) {
                request.stage = stage;
            }
        }
    }

    pub(super) fn take(id: &str) -> Option<u64> {
        let mut slot = REQUEST.lock().ok()?;
        let request = slot.as_mut().filter(|r| r.pending(id))?;
        request.consent = Consent::Consumed;
        request.stage = Stage::Checking;
        Some(request.token)
    }

    const ROOTS: [&str; 2] = [
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex",
        "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex",
    ];
    // Xcode 27C47. Never use an unpinned branch, executable mirror response
    // or server-provided path. No phone identifiers go to the mirror.
    const FILES: [(&str, usize, &str); 5] = [
        (
            "BuildManifest.plist",
            804097,
            "82dfaea6380c3c4e4c9f2d367b0f8524d3ccf3669ad5ce7d4a4f84b9daed61cb",
        ),
        (
            "Image.dmg.trustcache",
            1983,
            "d679b8aba65c3b38a0effb50c6e64865bcf83501bf614e212bd1343731b540ba",
        ),
        (
            "Image.dmg.cryptex_info",
            428,
            "d4cc2a0ac05e7df055e508a121188f046e0c811fb51df3196b47fa6d27631dfc",
        ),
        (
            "Image.dmg.root_hash",
            229,
            "757685da3dbc0d572682359ae9fb6ddcc53bf46f9af178359d55a03c6d40f500",
        ),
        (
            "Image.dmg",
            19717632,
            "e4b0de4bdf85edaacd01da60813e19aace08c727acb4ceb0e5309c7a3d2d8cea",
        ),
    ];

    fn valid(bytes: &[u8], file: (&str, usize, &str)) -> bool {
        bytes.len() == file.1 && format!("{:x}", Sha256::digest(bytes)) == file.2
    }

    // Only public, pinned assets. Never cache personalized signing state.
    // iOS sets HOME to this app's sandbox. A missing or evicted cache is harmless.
    fn cache_directory() -> Option<std::path::PathBuf> {
        if !cfg!(target_os = "ios") { return None; }
        let home = std::path::PathBuf::from(std::env::var_os("HOME")?);
        home.is_absolute().then(|| home.join("Library/Caches/SkyPhoneDDI"))
    }

    fn cached(directory: &std::path::Path, file: (&str, usize, &str)) -> Option<Vec<u8>> {
        let path = directory.join(file.2);
        if std::fs::metadata(&path).ok()?.len() != file.1 as u64 { return None; }
        let bytes = std::fs::read(path).ok()?;
        valid(&bytes, file).then_some(bytes)
    }

    fn store_verified(directory: &std::path::Path, digest: &str, bytes: &[u8]) {
        if std::fs::create_dir_all(directory).is_err() { return; }
        // Only one native preparation may run at once. Readers see complete files.
        let temp = directory.join(format!("{digest}.partial"));
        if std::fs::write(&temp, bytes).is_err() || std::fs::rename(&temp, directory.join(digest)).is_err() {
            let _ = std::fs::remove_file(temp);
        }
    }

    async fn download(root: &str, index: usize) -> Result<Vec<u8>, Stage> {
        let file = FILES[index];
        let response = idevice::http::HttpRequest::get(format!("{root}/{}", file.0))
            .https_only().send().await.map_err(|_| Stage::Download)?;
        if response.status != 200 { return Err(Stage::Download); }
        if !valid(&response.body, file) {
            return Err(Stage::Verify);
        }
        Ok(response.body)
    }

    // Two mirrors can take up to 186s combined. Reserve another 54s for
    // device checks, personalization, transfer and confirmation.
    pub(super) const PREPARATION_TIMEOUT: Duration = Duration::from_secs(240);

    fn download_timeout(file: &str) -> Duration {
        Duration::from_secs(match file {
            "BuildManifest.plist" => 15,
            "Image.dmg" => 60,
            _ => 6,
        })
    }

    async fn assets(token: u64, roots: [&str; 2]) -> Result<Cryptex1Assets, PublicFailure> {
        assets_from(token, roots, cache_directory().as_deref()).await
    }

    async fn assets_from(token: u64, roots: [&str; 2], directory: Option<&std::path::Path>) -> Result<Cryptex1Assets, PublicFailure> {
        let mut preferred = 0;
        let mut parts = Vec::new();
        for index in 0..FILES.len() {
            if let Some(bytes) = directory.and_then(|dir| cached(dir, FILES[index])) {
                parts.push(bytes);
                continue;
            }
            report(token, Stage::Download);
            // Switch mirrors on failure and keep the working one for subsequent files.
            let timeout = download_timeout(FILES[index].0);
            let mut failure = Stage::Download;
            let mut part = None;
            for _ in 0..2 {
                let stage = match tokio::time::timeout(timeout, download(roots[preferred], index)).await {
                    Ok(Ok(bytes)) => {
                        if let Some(dir) = directory { store_verified(dir, FILES[index].2, &bytes); }
                        part = Some(bytes);
                        break;
                    }
                    Ok(Err(reason)) => reason,
                    Err(_) => Stage::Download,
                };
                if matches!(stage, Stage::Verify) { failure = Stage::Verify; }
                preferred ^= 1;
            }
            parts.push(part.ok_or_else(|| {
                report(token, failure);
                developer_image_unavailable()
            })?);
        }
        report(token, Stage::Verify);
        let [manifest, trust, info, hash, image]: [Vec<u8>; 5] = parts.try_into()
            .map_err(|_| developer_image_incompatible())?;
        let manifest: plist::Dictionary =
            plist::from_bytes(&manifest).map_err(|_| developer_image_incompatible())?;
        let identity = idevice::tss::select_cryptex_build_identity(&manifest)
            .map_err(|_| developer_image_incompatible())?;
        Ok(Cryptex1Assets::from_parts(image, trust, info, hash, identity.clone()))
    }

    async fn inventory(
        provider: &mut impl RsdProvider,
        handshake: &mut RsdHandshake,
    ) -> Result<Option<cryptexd::InstalledCryptex>, PublicFailure> {
        let installed = tokio::time::timeout(
            DEVELOPER_READINESS_TIMEOUT,
            cryptexd::installed_ddi(provider, handshake),
        )
        .await
        .map_err(|_| developer_image_connection_failed())?
        .map_err(|_| developer_image_connection_failed())?;
        Ok(installed)
    }

    // A partially available control stack is never a reason to remove an image.
    fn has_registered_controls(
        before: Option<&cryptexd::InstalledCryptex>,
        handshake: &RsdHandshake,
    ) -> bool {
        before.is_some() && [SCREENSHOT_SERVICE, UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE]
            .iter().any(|name| handshake.services.contains_key(*name))
    }

    pub(super) async fn prepare(
        provider: &mut impl RsdProvider,
        handshake: &mut RsdHandshake,
        token: Option<u64>,
    ) -> Result<DeveloperReady, PublicFailure> {
        let service = handshake
            .services
            .get("com.apple.security.cryptexd.remote")
            .ok_or_else(developer_image_incompatible)?;
        let supported = service.features.as_ref().is_some_and(|features| {
            [
                cryptexd::FEATURE_CRYPTEX_INSTALL,
                cryptexd::FEATURE_READ_IDENTIFIERS,
            ]
            .iter()
            .all(|key| features.iter().any(|v| v == key))
        });
        let before = inventory(provider, handshake).await?;
        if has_registered_controls(before.as_ref(), handshake) {
            return Ok(DeveloperReady);
        }
        // Installed and mounted are independent after a manual unmount.
        // Require a successful, empty mount inventory before offering repair.
        if cryptexd::require_empty_mounts(provider, handshake).await.is_err() {
            return Err(developer_image_incompatible());
        }
        if !supported {
            return Err(developer_image_incompatible());
        }
        let token = token.ok_or_else(developer_image_unavailable)?;
        let bundle = assets(token, ROOTS).await?;
        report(token, Stage::Checking);
        let progress = |stage| {
            use cryptexd::InstallStage;
            report(token, match stage {
                InstallStage::Identifiers => Stage::Identifiers,
                InstallStage::Signing => Stage::Signing,
                InstallStage::Transfer => Stage::Transfer,
                InstallStage::Confirm => Stage::Confirm,
            });
        };
        let after = inventory(provider, handshake).await?;
        if before != after {
            return Err(developer_image_incompatible());
        }
        if let Err(error) = cryptexd::install_ddi(provider, handshake, &bundle, before.as_ref(), progress).await {
            // A failed repair may already have removed the stale registration.
            // Always start with fresh inventories on the next explicit attempt.
            if before.is_some() { return Err(developer_image_incompatible()); }
            if !matches!(error, IdeviceError::Socket(_) | IdeviceError::ImageNotMounted) {
                return Err(developer_image_incompatible());
            }
            // A dropped transfer may have committed. Only retry once, in this
            // foreground request, after a separate successful absence check.
            tokio::time::sleep(Duration::from_secs(1)).await;
            let installed = tokio::time::timeout(
                Duration::from_secs(5),
                cryptexd::installed_ddi(provider, handshake),
            ).await.map_err(|_| developer_image_unavailable())?
                .map_err(|_| developer_image_unavailable())?;
            if installed.is_none() {
                cryptexd::install_ddi(provider, handshake, &bundle, None, progress)
                    .await
                    .map_err(|_| developer_image_unavailable())?;
            }
        }
        Ok(DeveloperReady)
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        static TEST_OWNER: Mutex<()> = Mutex::new(());
        #[test]
        fn registration_without_services_still_needs_a_mount_check() {
            let image = cryptexd::InstalledCryptex {
                identifier: "com.apple.MobileAsset.DDI".into(), version: "1".into(),
            };
            let mut peer = RsdHandshake {
                services: Default::default(), protocol_version: 1,
                properties: Default::default(), uuid: String::new(),
            };
            assert!(!has_registered_controls(Some(&image), &peer));
            for name in [SCREENSHOT_SERVICE, UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE] {
                peer.services.clear();
                peer.services.insert(name.into(), idevice::rsd::RsdService {
                    entitlement: String::new(), port: 1, uses_remote_xpc: true,
                    features: None, service_version: None,
                });
                assert!(has_registered_controls(Some(&image), &peer));
            }
        }

        #[test]
        fn missing_image_requires_an_unambiguous_inventory() {
            use plist::{Dictionary, Value};
            assert!(cryptexd::parse_inventory(None).is_err());
            let mut reply = Dictionary::new();
            assert!(cryptexd::parse_inventory(Some(&Value::Dictionary(reply.clone()))).is_err());
            let mut check = |entries| {
                reply.insert("remote-cryptex-array".into(), Value::Array(entries));
                cryptexd::parse_inventory(Some(&Value::Dictionary(reply.clone())))
            };
            assert!(check(vec![]).unwrap().is_empty());
            assert!(check(vec![Value::Dictionary(Dictionary::new())]).is_err());
            let mut entry = Dictionary::new();
            entry.insert("remote-cryptex-identifier".into(), Value::String(String::new()));
            assert!(check(vec![Value::Dictionary(entry.clone())]).is_err());
            entry.insert("remote-cryptex-identifier".into(), Value::String("com.apple.MobileAsset.DDI".into()));
            let image = Value::Dictionary(entry);
            assert!(check(vec![image.clone(), Value::Boolean(false)]).is_err());
            assert_eq!(check(vec![image]).unwrap()[0].identifier, "com.apple.MobileAsset.DDI");
        }

        #[test]
        fn transfer_uses_partial_window_before_waiting_for_credit() {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            rt.block_on(async {
                let (socket, mut peer) = tokio::io::duplex(8192);
                let mut client = idevice::RemoteXpcClient::new(socket).await.unwrap();
                let receiver = tokio::spawn(async move {
                    let mut magic = [0; 24];
                    peer.read_exact(&mut magic).await.unwrap();
                    let mut received = Vec::new();
                    let mut limit = 65535;
                    loop {
                        let mut header = [0; 9];
                        peer.read_exact(&mut header).await.unwrap();
                        let size = u32::from_be_bytes([0, header[0], header[1], header[2]]) as usize;
                        let mut bytes = vec![0; size];
                        peer.read_exact(&mut bytes).await.unwrap();
                        if header[3] != 0 { continue; }
                        assert!(size <= 16384);
                        received.extend(bytes);
                        assert!(received.len() <= limit);
                        if header[4] & 1 != 0 { return received; }
                        // Grant credit only after the previous window is consumed.
                        if received.len() == limit {
                            for stream in [0, 5] {
                                peer.write_all(&[0,0,4,8,0,0,0,0,stream,0,0,16,0]).await.unwrap();
                            }
                            limit += 4096;
                        }
                    }
                });
                let data = vec![0x5a; 100_000];
                tokio::time::timeout(Duration::from_secs(2), async {
                    client.send_file_transfer(1, &data).await.unwrap();
                    let received = receiver.await.unwrap();
                    assert_eq!(&received[24..], data.as_slice());
                }).await.expect("file transfer stalled waiting for full-size credit");
            });
        }
        #[test]
        fn exclusive_consent_cancellation_and_single_use() {
            let _guard = TEST_OWNER.lock().unwrap();
            let reserve = || unsafe { skyphone_prepare_ddi(c"phone".as_ptr()) };
            let first = reserve();
            assert_ne!(first, 0);
            assert!(!pending("phone") && take("phone").is_none());
            assert_eq!(reserve(), 0);
            assert!(!skyphone_arm_ddi(0));
            assert!(skyphone_arm_ddi(first));
            let rejected = unsafe { skyphone_prepare_ddi(c"other".as_ptr()) };
            assert_eq!(rejected, 0);
            skyphone_finish_ddi(rejected);
            assert!(!pending("other") && take("other").is_none());
            assert!(pending("phone"));
            skyphone_finish_ddi(first);
            assert!(take("phone").is_none());

            let next = reserve();
            assert_ne!(next, first);
            assert!(skyphone_arm_ddi(next));
            skyphone_finish_ddi(first); // delayed cancellation of a previous attempt
            assert_eq!(take("phone"), Some(next));
            report(next, Stage::Signing);
            report(first, Stage::Transfer);
            assert_eq!(skyphone_ddi_stage(next), 5);
            assert_eq!(skyphone_ddi_stage(first), 0);
            assert!(take("phone").is_none() && !skyphone_arm_ddi(next));
            assert_eq!(reserve(), 0);
            skyphone_finish_ddi(next);
            let cancelled = reserve();
            assert_ne!(cancelled, 0);
            skyphone_finish_ddi(cancelled);
            assert!(!skyphone_arm_ddi(cancelled));
        }
        #[test]
        fn preparation_budget_covers_both_mirrors_and_installation() {
            let seconds = FILES.map(|file| download_timeout(file.0).as_secs());
            assert_eq!(seconds, [15, 6, 6, 6, 60]);
            let worst_case = ROOTS.len() as u64 * seconds.iter().sum::<u64>();
            assert!(PREPARATION_TIMEOUT.as_secs() >= worst_case + 54);
        }
        #[test]
        fn cache_revalidates_size_and_digest() {
            let dir = std::env::temp_dir().join(format!("ddi-check-{}", std::process::id()));
            let file = ("test", 3, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
            store_verified(&dir, file.2, b"abc");
            assert_eq!(cached(&dir, file).unwrap(), b"abc");
            for bad in [b"abd".as_slice(), b"ab"] {
                std::fs::write(dir.join(file.2), bad).unwrap();
                assert!(cached(&dir, file).is_none());
            }
            std::fs::remove_dir_all(dir).unwrap();
        }

        #[test]
        fn rejects_corrupt_or_short_downloads() {
            let file = (
                "test",
                3,
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            );
            assert!(valid(b"abc", file));
            assert!(!valid(b"abd", file));
            assert!(!valid(b"ab", file));
        }
        #[test]
        #[ignore = "downloads the pinned DDI, no device or personalization"]
        fn download_and_parse() {
            let _guard = TEST_OWNER.lock().unwrap();
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            let token = unsafe { skyphone_prepare_ddi(c"test".as_ptr()) };
            assert_ne!(token, 0);
            let dir = std::env::temp_dir().join(format!("ddi-download-{}", std::process::id()));
            let bundle = rt.block_on(assets_from(token, ROOTS, Some(&dir))).unwrap();
            let offline = ["https://127.0.0.1:1"; 2];
            rt.block_on(assets_from(token, offline, Some(&dir))).unwrap();
            std::fs::remove_dir_all(dir).unwrap();
            let alternate = rt.block_on(assets(token, ["https://127.0.0.1:1", ROOTS[1]])).unwrap();
            skyphone_finish_ddi(token);
            alternate.nonce_domain().unwrap();
            alternate.cryptex1_properties().unwrap();
            bundle.nonce_domain().unwrap();
            bundle.cryptex1_properties().unwrap();
        }
    }
}

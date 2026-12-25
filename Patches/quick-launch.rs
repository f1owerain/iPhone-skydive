// Only the active paired screenshot session may consume a launch request.
// No caller-supplied bundle IDs, arguments, environment, or process controls.
mod quick_launch {
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use tokio::sync::Notify;
    static WAKE: Notify = Notify::const_new();

    // Callback only schedules a Swift task. Never call back into SLOT synchronously.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_watch_launch(id: u64, callback: extern "C" fn(u64)) {
        if let Ok(mut slot) = SLOT.lock() {
            if let Some(r) = slot.2.as_mut().filter(|r| r.id == id && matches!(r.status, 0 | 2)) {
                r.callback = Some(callback);
                return;
            }
        }
        callback(id);
    }

    struct Request {
        callback: Option<extern "C" fn(u64)>,
        picked: Option<Instant>,
        finished: Option<Instant>,
        id: u64,
        target: Target,
        catalog: Vec<u8>,
        created: Instant,
        status: i32,
    }
    #[derive(Clone, Debug, PartialEq, Eq)]
    enum Target {
        Fixed(&'static str),
        DisplayName(String),
        Paste(String),
        Catalog,
    }
    static SLOT: Mutex<(bool, u64, Option<Request>)> = Mutex::new((false, 0, None));

    pub(super) struct Owner;
    impl Owner {
        pub(super) fn register() -> Option<Self> {
            let mut slot = SLOT.lock().ok()?;
            if slot.0 { return None; }
            slot.0 = true;
            Some(Self)
        }

        fn next(&self) -> Option<(u64, Target)> {
            let mut slot = SLOT.lock().ok()?;
            let r = slot.2.as_mut()?;
            if r.status != 0 { return None; }
            if r.created.elapsed() > Duration::from_millis(1200) {
                r.status = -1;
                if let Some(wake) = r.callback.take() { wake(r.id); }
                return None;
            }
            r.picked = Some(Instant::now());
            r.status = 2;
            Some((r.id, r.target.clone()))
        }
    }
    impl Drop for Owner {
        fn drop(&mut self) {
            if let Ok(mut slot) = SLOT.lock() {
                slot.0 = false;
                if let Some(r) = slot.2.as_mut() {
                    if let Some(wake) = r.callback.take() { wake(r.id); }
                }
                slot.2 = None;
            }
        }
    }

    /// Start a fixed launch, returning zero when no session can accept it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_begin(target: u32) -> u64 {
        let bundle = match target {
            1 => "com.apple.mobiletimer",
            2 => "com.spotify.client",
            3 => "com.apple.Maps",
            _ => return 0,
        };
        enqueue(Target::Fixed(bundle))
    }

    // iOS can prefix localized names with a direction mark (e.g. WhatsApp).
    // Speech may insert word spaces. Require a unique full key, never a prefix.
    fn display_key(name: &str) -> String {
        name.chars()
            .filter(|c| !c.is_whitespace() && !matches!(*c, '\u{200e}' | '\u{200f}'))
            .flat_map(char::to_lowercase)
            .collect()
    }

    /// Queue an installed-app lookup by display name.
    ///
    /// The caller must supply a readable buffer of `length` bytes.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skydive_launch_begin_named(name: *const u8, length: usize) -> u64 {
        if name.is_null() || !(1..=160).contains(&length) { return 0; }
        // Copy the validated name before the caller's buffer goes out of scope.
        let bytes = unsafe { std::slice::from_raw_parts(name, length) };
        let Ok(name) = std::str::from_utf8(bytes) else { return 0 };
        let name = name.trim();
        if name.is_empty() || name.chars().any(|c| c.is_control() || c == '[' || c == ']') {
            return 0;
        }
        let key = display_key(name);
        if key.is_empty() { return 0; }
        enqueue(Target::DisplayName(key))
    }

    /// # Safety
    /// The caller provides length readable UTF-8 bytes for this call only.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_stage_text(bytes: *const u8, length: usize) -> u64 {
        if bytes.is_null() || !(1..=4096).contains(&length) { return 0; }
        let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, length) }) else { return 0 };
        if text.chars().any(char::is_control) { return 0; }
        enqueue(Target::Paste(text.to_owned()))
    }

    fn enqueue(target: Target) -> u64 {
        let Ok(mut slot) = SLOT.lock() else { return 0 };
        if !slot.0 || slot.2.is_some() { return 0; }
        slot.1 = slot.1.wrapping_add(1).max(1);
        slot.2 = Some(Request { callback: None, id: slot.1, target, catalog: Vec::new(), created: Instant::now(), status: 0, picked: None, finished: None });
        WAKE.notify_one();
        slot.1
    }

    // The local settings page explicitly requests names only. No bundle identifiers,
    // hidden apps, launch arguments or persisted list cross this interface.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_apps_begin() -> u64 { enqueue(Target::Catalog) }

    /// # Safety
    /// If non-null, destination must refer to capacity writable bytes.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skydive_apps_read(id: u64, destination: *mut u8, capacity: usize) -> usize {
        let Ok(slot) = SLOT.lock() else { return 0 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id && r.status == 1 && r.target == Target::Catalog)
            else { return 0 };
        if !destination.is_null() && capacity >= r.catalog.len() {
            unsafe { std::ptr::copy_nonoverlapping(r.catalog.as_ptr(), destination, r.catalog.len()) };
        }
        r.catalog.len()
    }

    /// Zero pending, one accepted, negative on failure or no unique app match.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_poll(id: u64, clear: bool) -> i32 {
        let Ok(mut slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let status = r.status;
        if clear { slot.2 = None; }
        if status == 2 { 0 } else { status }
    }

    pub(super) fn finish(id: u64, status: i32) {
        if let Ok(mut slot) = SLOT.lock() {
            if let Some(r) = slot.2.as_mut().filter(|r| r.id == id) {
                r.finished = Some(Instant::now());
                r.status = status;
                if let Some(wake) = r.callback.take() { wake(r.id); }
            }
        }
    }

    /// Only advertise the app service when this phone exposes it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_available() -> bool {
        SLOT.lock().is_ok_and(|slot| slot.0)
    }

    /// Monotonic queue or service time. No app identifiers are recorded.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_ms(id: u64, service: bool) -> i32 {
        let Ok(slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let Some(picked) = r.picked else { return -1 };
        let elapsed = if service {
            r.finished.unwrap_or_else(Instant::now).duration_since(picked)
        } else { picked.duration_since(r.created) };
        elapsed.as_millis().min(i32::MAX as u128) as i32
    }

    pub(super) async fn serve(mut adapter: super::tcp::handle::AdapterHandle,
                              mut handshake: super::RsdHandshake) {
        use idevice::{RsdService, core_device::AppServiceClient};
        use tokio::time::timeout;
        if super::require_prepared_service(&handshake, &AppServiceClient::rsd_service_name()).is_err() {
            return std::future::pending().await;
        }
        let Some(owner) = Owner::register() else { return std::future::pending().await };
        let mut client = None;
        // Cache only visible names on this connection. Preserve ambiguity and
        // never extend the lifetime on a hit. Suspension drops the worker.
        let mut names = std::collections::HashMap::<String, Option<String>>::new();
        let mut refreshed = None::<tokio::time::Instant>;
        loop {
            // Prewarm when first polled. Never replay a possibly delivered
            // command. Discard an interrupted XPC stream before the next use.
            if client.is_none() {
                client = timeout(Duration::from_millis(850),
                    AppServiceClient::connect_rsd(&mut adapter, &mut handshake)).await.ok().and_then(Result::ok);
            }
            WAKE.notified().await;
            let Some((id, target)) = owner.next() else { continue };
            if let Target::Paste(text) = &target {
                let staged = timeout(Duration::from_secs(6),
                    super::stage_text(&mut adapter, &mut handshake, id, text)).await;
                if skydive_launch_poll(id, false) == 0 {
                    finish(id, if matches!(staged, Ok(Ok(()))) { 1 } else { -2 });
                }
                continue;
            }
            let Some(active) = client.as_mut() else {
                finish(id, -2);
                continue;
            };
            let status = timeout(Duration::from_millis(2500), async {

                let bundle = match &target {
                    Target::Paste(_) => unreachable!(),
                    Target::Catalog => {
                        let Ok(installed) = active.list_apps(false, true, false, false, true).await else {
                            return -2;
                        };
                        let mut visible = std::collections::BTreeMap::<String, Option<String>>::new();
                        for app in installed {
                            if app.is_hidden || app.is_internal || app.is_app_clip { continue; }
                            let key = display_key(&app.name);
                            if key.is_empty() { continue; }
                            // Ambiguous display names cannot be safely launched by name.
                            visible.entry(key).and_modify(|item| *item = None).or_insert(Some(app.name));
                        }
                        let mut bytes = Vec::new();
                        for name in visible.into_values().flatten() {
                            let name = name.trim();
                            if name.len() > 160 || name.chars().any(|c| c.is_control() || c == '[' || c == ']') { continue; }
                            if bytes.len() + name.len() + 1 > 512 * 1024 { return -2; }
                            bytes.extend_from_slice(name.as_bytes());
                            bytes.push(b'\n');
                        }
                        names.clear();
                        let Ok(mut slot) = SLOT.lock() else { return -1 };
                        let Some(r) = slot.2.as_mut().filter(|r| r.id == id) else { return -1 };
                        r.catalog = bytes;
                        return 1;
                    }
                    Target::Fixed(bundle) => *bundle,
                    Target::DisplayName(name) => {
                        if !refreshed.is_some_and(|at| at.elapsed() < Duration::from_secs(10))
                            || !names.contains_key(name) {
                            let Ok(installed) = active.list_apps(false, true, false, false, true).await else {
                                return -2;
                            };
                            names.clear();
                            for app in installed {
                                if app.is_hidden || app.is_internal || app.is_app_clip { continue; }
                                names.entry(display_key(&app.name))
                                    .and_modify(|entry| *entry = None)
                                    .or_insert(Some(app.bundle_identifier));
                            }
                            refreshed = Some(tokio::time::Instant::now());
                        }
                        let Some(Some(bundle)) = names.get(name) else { return -5 };
                        bundle.as_str()
                    }
                };
                // The request may have expired or been cancelled during lookup.
                if skydive_launch_poll(id, false) != 0 { return -1; }
                match active.launch_application(bundle, &[], false, false, None, None, None).await {
                    Ok(_) => 1,
                    Err(_) => -3,
                }
            }).await.unwrap_or(-4);
            if matches!(status, -2 | -3 | -4) {
                client = None;
                names.clear();
                refreshed = None;
            }
            finish(id, status);
        }
    }

    #[cfg(test)]
    #[test]
    fn scoped_requests() {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NOTIFIED: AtomicU64 = AtomicU64::new(0);
        extern "C" fn wake(id: u64) { NOTIFIED.store(id, Ordering::SeqCst); }
        assert_eq!(skydive_launch_begin(1), 0);
        let owner = Owner::register().unwrap();
        assert!(Owner::register().is_none());
        assert!(skydive_launch_available());
        let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        rt.block_on(async {
            let id = skydive_launch_begin(3);
            tokio::time::timeout(Duration::from_millis(50), WAKE.notified()).await.unwrap();
            assert_eq!(owner.next(), Some((id, Target::Fixed("com.apple.Maps"))));
            skydive_watch_launch(id, wake);
            assert_eq!(NOTIFIED.load(Ordering::SeqCst), 0);
            finish(id, 1);
            assert_eq!(NOTIFIED.swap(0, Ordering::SeqCst), id);
            skydive_watch_launch(id, wake);
            assert_eq!(NOTIFIED.swap(0, Ordering::SeqCst), id);
            assert!(skydive_launch_ms(id, false) >= 0 && skydive_launch_ms(id, true) >= 0);
            skydive_launch_poll(id, true);
        });
        assert_eq!(skydive_launch_begin(4), 0);
        let first = skydive_launch_begin(1);
        assert_ne!(first, 0);
        assert_eq!(skydive_launch_begin(2), 0);
        assert_eq!(owner.next(), Some((first, Target::Fixed("com.apple.mobiletimer"))));
        assert_eq!(owner.next(), None);
        skydive_launch_poll(first, true);
        let second = skydive_launch_begin(2);
        finish(first, 1);
        assert_eq!(skydive_launch_poll(second, false), 0);
        assert_eq!(owner.next(), Some((second, Target::Fixed("com.spotify.client"))));
        finish(second, 1);
        assert_eq!(skydive_launch_poll(second, false), 1);
        drop(owner);
        assert!(!skydive_launch_available());
        assert_eq!(skydive_launch_poll(second, false), -1);
    }
}

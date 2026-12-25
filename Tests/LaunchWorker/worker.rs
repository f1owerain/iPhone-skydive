#![allow(dead_code)]
extern crate self as idevice;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
static CONNECTIONS: AtomicUsize = AtomicUsize::new(0);
static LISTS: AtomicUsize = AtomicUsize::new(0);
static REQUESTS: AtomicUsize = AtomicUsize::new(0);
mod tcp {
    pub mod handle {
        pub struct AdapterHandle;
    }
}
struct RsdHandshake;
fn require_prepared_service(_: &RsdHandshake, _: &str) -> Result<(), ()> {
    Ok(())
}
trait RsdService {
    fn rsd_service_name() -> String;
}
mod core_device {
    use super::*;
    pub struct AppListEntry {
        pub name: String,
        pub bundle_identifier: String,
        pub is_hidden: bool,
        pub is_internal: bool,
        pub is_app_clip: bool,
    }
    pub struct AppServiceClient;
    impl RsdService for AppServiceClient {
        fn rsd_service_name() -> String {
            "appservice".into()
        }
    }
    impl AppServiceClient {
        pub async fn list_apps(
            &mut self,
            clips: bool,
            removable: bool,
            hidden: bool,
            internal: bool,
            default_apps: bool,
        ) -> Result<Vec<AppListEntry>, ()> {
            LISTS.fetch_add(1, SeqCst);
            assert!(!clips && removable && !hidden && !internal && default_apps);
            Ok([
                ("Calendar", "com.apple.mobilecal", false),
                ("\u{200e}WhatsApp", "net.whatsapp.WhatsApp", false),
                ("Sky App", "first", false),
                ("SkyApp", "second", false),
                ("Secret", "hidden", true),
                ("Notes", "notes.one", false),
                ("Notes", "notes.two", false),
            ].into_iter().map(|(name, bundle, hidden)| AppListEntry {
                name: name.into(),
                bundle_identifier: bundle.into(),
                is_hidden: hidden,
                is_internal: false,
                is_app_clip: false,
            }).collect())
        }

        pub async fn connect_rsd(
            _: &mut tcp::handle::AdapterHandle,
            _: &mut RsdHandshake,
        ) -> Result<Self, ()> {
            CONNECTIONS.fetch_add(1, SeqCst);
            Ok(Self)
        }
        pub async fn launch_application(
            &mut self,
            target: &str,
            args: &[&str],
            kill: bool,
            suspended: bool,
            _: Option<()>,
            _: Option<()>,
            _: Option<()>,
        ) -> Result<(), ()> {
            assert!(args.is_empty() && !kill && !suspended);
            assert!(matches!(target, "com.apple.mobiletimer" | "com.spotify.client"
                | "com.apple.Maps" | "com.apple.mobilecal" | "net.whatsapp.WhatsApp"));
            REQUESTS.fetch_add(1, SeqCst);
            if target == "com.apple.Maps" {
                std::future::pending().await
            } else {
                Ok(())
            }
        }
    }
}
include!("quick-launch.rs");

#[tokio::test(start_paused = true)]
async fn connection_reuse_and_timeout() {
    use quick_launch::*;
    let worker = tokio::spawn(serve(tcp::handle::AdapterHandle, RsdHandshake));
    tokio::task::yield_now().await;
    for target in [1, 2, 3, 1] {
        let id = skydive_launch_begin(target);
        assert_ne!(id, 0);
        tokio::task::yield_now().await;
        if target == 3 {
            assert_eq!(CONNECTIONS.load(SeqCst), 1);
            tokio::time::advance(std::time::Duration::from_secs(3)).await;
            tokio::task::yield_now().await;
        }
        assert_eq!(
            skydive_launch_poll(id, true),
            if target == 3 { -4 } else { 1 }
        );
    }
    assert_eq!(REQUESTS.load(SeqCst), 4);
    assert_eq!(CONNECTIONS.load(SeqCst), 2);
    for (name, status) in [
        ("CALENDAR", 1),
        ("WhatsApp", 1),
        ("Whats App", 1),
        ("Notes", -5),
        ("Whats", -5),
        ("SkyApp", -5),
        ("Notes", -5),
        ("Secret", -5),
        ("com.apple.mobilecal", -5),
    ] {
        if name == "Whats" {
            assert_eq!(LISTS.load(SeqCst), 1);
            tokio::time::advance(std::time::Duration::from_secs(11)).await;
        }
        let id = unsafe { skydive_launch_begin_named(name.as_ptr(), name.len()) };
        assert_ne!(id, 0);
        tokio::task::yield_now().await;
        assert_eq!(skydive_launch_poll(id, true), status);
    }
    assert_eq!(REQUESTS.load(SeqCst), 7);
    assert_eq!(CONNECTIONS.load(SeqCst), 2);
    assert_eq!(LISTS.load(SeqCst), 4);
    let list = skydive_apps_begin();
    assert_ne!(list, 0);
    tokio::task::yield_now().await;
    assert_eq!(skydive_launch_poll(list, false), 1);
    let len = unsafe { skydive_apps_read(list, std::ptr::null_mut(), 0) };
    let mut names = vec![0u8; len];
    unsafe { skydive_apps_read(list, names.as_mut_ptr(), len - 1); }
    assert_eq!(names, vec![0u8; len]);
    unsafe { skydive_apps_read(list, names.as_mut_ptr(), len); }
    assert_eq!(String::from_utf8(names).unwrap(), "Calendar\n\u{200e}WhatsApp\n");
    assert_eq!(skydive_launch_poll(list, true), 1);
    assert_eq!(unsafe { skydive_apps_read(list, std::ptr::null_mut(), 0) }, 0);
    assert_eq!(REQUESTS.load(SeqCst), 7);
    let stage = |bytes: &[u8]| unsafe { skyphone_stage_text(bytes.as_ptr(), bytes.len()) };
    for invalid in [b"".as_slice(), b"a\nb", b"a\0b", &[0xff], &[b'a';4097]] {
        assert_eq!(stage(invalid), 0);
    }
    let text = "Café 東京 👋".as_bytes();
    let id = stage(text);
    assert_ne!(id, 0);
    assert_eq!(skydive_launch_begin(1), 0);
    tokio::task::yield_now().await;
    assert_eq!(skydive_launch_poll(id,false),1);
    assert_eq!(stage(text), 0, "no overlap before key release");
    assert_eq!(skydive_launch_poll(id,true),1);
    assert_eq!(PASTES.load(SeqCst),1);
    let cancelled = stage(text);
    assert_ne!(cancelled,0);
    skydive_launch_poll(cancelled,true);
    tokio::task::yield_now().await;
    assert_eq!(PASTES.load(SeqCst),1);
    let next = stage(text);
    assert_ne!(next, 0);
    tokio::task::yield_now().await;
    assert_eq!(skydive_launch_poll(next, false), 0, "wait for previous restore");
    tokio::time::advance(std::time::Duration::from_millis(400)).await;
    tokio::task::yield_now().await;
    assert_eq!(skydive_launch_poll(next, true), 1);
    assert_eq!(PASTES.load(SeqCst), 2);
    // The capture loop drops the launch worker on suspension. A pending
    // request must neither survive that drop nor wake up in its replacement.
    let queued = skydive_launch_begin(1);
    assert_ne!(queued, 0);
    worker.abort();
    let _ = worker.await;
    assert!(!skydive_launch_available());
    assert_eq!(skydive_launch_poll(queued, false), -1);
    assert_eq!(skydive_launch_begin(1), 0);
    let replacement = tokio::spawn(serve(tcp::handle::AdapterHandle, RsdHandshake));
    tokio::task::yield_now().await;
    assert_eq!(REQUESTS.load(SeqCst), 7);
    let fresh = skydive_launch_begin(2);
    assert_ne!(fresh, 0);
    tokio::task::yield_now().await;
    assert_eq!(skydive_launch_poll(fresh, true), 1);
    assert_eq!(REQUESTS.load(SeqCst), 8);
    replacement.abort();
    let _ = replacement.await;
}

static PASTES: AtomicUsize = AtomicUsize::new(0);
async fn stage_text(_: &mut tcp::handle::AdapterHandle, _: &mut RsdHandshake, id: u64, text: &str) -> Result<(), ()> {
    assert_eq!(text, "Café 東京 👋");
    PASTES.fetch_add(1, SeqCst);
    quick_launch::finish(id, 1);
    tokio::time::sleep(std::time::Duration::from_millis(350)).await;
    Ok(())
}

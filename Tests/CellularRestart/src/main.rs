use std::time::Duration;
struct DeveloperReady;
struct RsdHandshake;
struct EventEmitter;
struct ControlGate;
type PublicFailure = ();
fn input_service_connection_failed() {}
mod tcp {
    pub mod handle {
        pub struct AdapterHandle;
    }
}
impl EventEmitter {
    fn input_suspended(&self) -> Result<(), ()> {
        Ok(())
    }
}
static OPEN: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
async fn run_png_input_probe(
    _: &DeveloperReady,
    _: &mut tcp::handle::AdapterHandle,
    _: &mut RsdHandshake,
    _: &EventEmitter,
    _: &mut ControlGate,
    park: &mut tokio::sync::watch::Receiver<bool>,
    mut cancel: tokio::sync::watch::Receiver<bool>,
) -> Result<(), ()> {
    OPEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    tokio::select! {_=park.changed()=>{},_=cancel.changed()=>{}}
    Ok(())
}
include!("../../../Patches/cellular-restart.rs");
#[tokio::main(flavor = "current_thread")]
async fn main() {
    tokio::time::pause();
    let (tx, rx) = tokio::sync::watch::channel(false);
    let task = tokio::spawn(async move {
        run_parkable(
            &DeveloperReady,
            &mut tcp::handle::AdapterHandle,
            &mut RsdHandshake,
            &EventEmitter,
            ControlGate,
            rx,
        )
        .await
    });
    tokio::task::yield_now().await;
    let key = skyphone_cellular_link(0, 0);
    assert_ne!(key, 0);
    for n in 1..=3 {
        assert_eq!(skyphone_cellular_link(key, 3), 0);
        assert_eq!(skyphone_cellular_link(key, 1), 1);
        tokio::task::yield_now().await;
        assert_eq!(skyphone_cellular_link(key, 2), 1);
        assert_eq!(skyphone_cellular_link(key + 1, 3), 0);
        tokio::time::advance(Duration::from_secs(5)).await;
        assert_eq!(OPEN.load(std::sync::atomic::Ordering::SeqCst), n);
        if n < 3 {
            assert_eq!(skyphone_cellular_link(key, 3), 1);
            tokio::task::yield_now().await;
        }
    }
    tokio::time::advance(Duration::from_secs(47)).await;
    task.await.unwrap().unwrap();
    assert_eq!(skyphone_cellular_link(key, 3), 0);
    drop(tx);
    // Disconnect while idle. An old owner cannot wake the replacement.
    let (disconnect, rx) = tokio::sync::watch::channel(false);
    let next = tokio::spawn(async move {
        run_parkable(
            &DeveloperReady,
            &mut tcp::handle::AdapterHandle,
            &mut RsdHandshake,
            &EventEmitter,
            ControlGate,
            rx,
        )
        .await
    });
    tokio::task::yield_now().await;
    let second = skyphone_cellular_link(0, 0);
    assert_ne!(key, second);
    assert_eq!(skyphone_cellular_link(key, 1), 0);
    assert_eq!(skyphone_cellular_link(second, 1), 1);
    tokio::task::yield_now().await;
    assert_eq!(skyphone_cellular_link(second, 2), 1);
    disconnect.send(true).unwrap();
    next.await.unwrap().unwrap();
    assert_eq!(skyphone_cellular_link(second, 3), 0);
    assert_eq!(skyphone_cellular_link(0, 0), 0);
    assert_eq!(OPEN.load(std::sync::atomic::Ordering::SeqCst), 4);
    println!("PASS: three service lifetimes, stale token, idle, timeout, disconnect");
}

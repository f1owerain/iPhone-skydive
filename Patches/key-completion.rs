// SkyPhone has one active phone control loop. Bind a one-shot completion
// to the actual queued key, so disposal on suspension also wakes the caller.
type KeyCallback = extern "C" fn(u64, bool);
static NEXT_KEY: std::sync::Mutex<Option<KeyCompletion>> = std::sync::Mutex::new(None);

pub(crate) struct KeyCompletion {
    id: u64,
    callback: Option<KeyCallback>,
}

impl KeyCompletion {
    pub(crate) fn released(mut self) {
        if let Some(callback) = self.callback.take() { callback(self.id, true); }
    }
}
impl Drop for KeyCompletion {
    fn drop(&mut self) {
        if let Some(callback) = self.callback.take() { callback(self.id, false); }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn skydive_track_key(id: u64, callback: KeyCallback) -> bool {
    let Ok(mut slot) = NEXT_KEY.lock() else { return false };
    if slot.is_some() { return false; }
    *slot = Some(KeyCompletion { id, callback: Some(callback) });
    true
}

#[unsafe(no_mangle)]
pub extern "C" fn skydive_cancel_key(id: u64) {
    if let Ok(mut slot) = NEXT_KEY.lock() {
        if slot.as_ref().is_some_and(|key| key.id == id) { slot.take(); }
    }
}

#[cfg(test)]
#[test]
fn release_and_discard_signal_only_the_queued_key() {
    use std::sync::atomic::{AtomicU64, Ordering};
    static RESULT: AtomicU64 = AtomicU64::new(0);
    extern "C" fn complete(id: u64, success: bool) {
        RESULT.store(id * 10 + u64::from(success), Ordering::SeqCst);
    }
    assert!(skydive_track_key(1, complete));
    assert!(!skydive_track_key(2, complete));
    let key = NEXT_KEY.lock().unwrap().take().unwrap();
    assert_eq!(RESULT.load(Ordering::SeqCst), 0);
    key.released();
    assert_eq!(RESULT.load(Ordering::SeqCst), 11);
    assert!(skydive_track_key(2, complete));
    skydive_cancel_key(1);
    assert_eq!(RESULT.load(Ordering::SeqCst), 11);
    drop(NEXT_KEY.lock().unwrap().take());
    assert_eq!(RESULT.load(Ordering::SeqCst), 20);
}

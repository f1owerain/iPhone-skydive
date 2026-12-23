// Only the PID stays in this session. No screen contents or identifiers cross the bridge.
struct Foreground {
    adapter: tcp::handle::AdapterHandle,
    port: Option<u16>,
    channel: Option<ictl_ax::Session<Box<dyn idevice::ReadWrite>>>,
    last: Option<i64>,
    failures: u8,
}

impl Foreground {
    async fn read(&mut self, port: u16) -> Option<i64> {
        let budget = Duration::from_millis(800);
        if self.channel.is_none() {
            let stream: Box<dyn idevice::ReadWrite> = Box::new(self.adapter.connect(port).await.ok()?);
            self.channel = Some(ictl_ax::Session::connect(stream, budget).await.ok()?);
        }
        let pid = self.channel.as_ref()?.frontmost_app_within(budget).await.ok()?.pid;
        (pid > 0).then_some(pid)
    }

    // Keep this future alive across captures. Retry the read channel independently
    // of HID. A sustained outage after a successful bind suspends input.
    async fn next_change(mut self) -> (Self, bool) {
        let Some(port) = self.port else { return std::future::pending().await };
        loop {
            if self.last.is_some() || self.failures != 0 {
                tokio::time::sleep(Duration::from_millis(if self.failures >= 3 { 900 } else { 250 })).await;
            }
            let result = tokio::time::timeout(Duration::from_millis(1100), self.read(port)).await;
            if let Ok(Some(pid)) = result {
                let changed = self.last.replace(pid).is_some_and(|old| old != pid);
                let restored = self.failures >= 3;
                self.failures = 0;
                if changed || restored { return (self, true); }
            } else {
                self.channel = None;
                self.failures = self.failures.saturating_add(1);
                if self.failures == 3 && self.last.is_some() { return (self, false); }
            }
        }
    }
}

async fn stage_text(adapter: &mut tcp::handle::AdapterHandle, handshake: &mut RsdHandshake,
                    id: u64, text: &str) -> Result<(), ()> {
    use idevice::core_device::{DataInclusionPolicy, PasteboardServiceClient, GENERAL_PASTEBOARD};
    use tokio::time::{sleep, timeout};
    let mut board = PasteboardServiceClient::connect_rsd(adapter, handshake).await.map_err(|_| ())?;
    let old = board.get_with_policy(GENERAL_PASTEBOARD, DataInclusionPolicy::Threshold(4 * 1024 * 1024))
        .await.map_err(|_| ())?;
    let revision = old.change_count.ok_or(())?;
    if !old.can_restore() { return Err(()); }
    // Reading rich items can take time. Abandon a stale snapshot before writing.
    let head = board.get_with_policy(GENERAL_PASTEBOARD, DataInclusionPolicy::AllPromised)
        .await.map_err(|_| ())?;
    if head.change_count != Some(revision) || quick_launch::skydive_launch_poll(id, false) != 0 {
        return Err(());
    }
    board.set_text(text, GENERAL_PASTEBOARD).await.map_err(|_| ())?;
    let current = board.get_with_policy(GENERAL_PASTEBOARD, DataInclusionPolicy::Threshold(8192))
        .await.map_err(|_| ())?;
    if !current.owns_paste(revision, text) { return Err(()); }

    // Swift retains the request through key-up, including on cancellation.
    // Keep this worker serialized until the target has had time to consume V.
    quick_launch::finish(id, 1);
    let _ = timeout(Duration::from_secs(2), async {
        while quick_launch::skydive_launch_poll(id, false) == 1 {
            sleep(Duration::from_millis(20)).await;
        }
    }).await;
    sleep(Duration::from_millis(350)).await;
    let latest = board.get_with_policy(GENERAL_PASTEBOARD, DataInclusionPolicy::Threshold(8192))
        .await.map_err(|_| ())?;
    if latest.owns_paste(revision, text) {
        board.restore_items(&old).await.map_err(|_| ())?;
    }
    Ok(())
}

// A single universal HID report with both bits can type a literal "v" on iOS.
// Use distinct Indigo edges and always attempt release, even on a partial write.
async fn paste_chord(hid: &mut IndigoHidClient<Box<dyn idevice::ReadWrite>>) -> Result<(), PublicFailure> {
    const COMMAND: u64 = 0xe3;
    const V: u64 = 0x19;
    modifier_chord(hid, COMMAND, V).await
}

// iOS can also interpret simultaneous Shift+8 as just 8. Keep modifier
// edges outside the key edges, and attempt both releases after errors.
async fn modifier_chord(hid: &mut IndigoHidClient<Box<dyn idevice::ReadWrite>>, modifier: u64, key: u64) -> Result<(), PublicFailure> {
    async fn edge(hid: &mut IndigoHidClient<Box<dyn idevice::ReadWrite>>, usage: u64, state: ButtonState) -> Result<(), PublicFailure> {
        tokio::time::timeout(Duration::from_millis(180), hid.send_keyboard(usage, state))
            .await.map_err(|_| input_service_connection_failed())?
            .map_err(|error| classify_hid_error(error, "keyboard_input"))
    }
    let pressed = edge(hid, modifier, ButtonState::Down).await;
    let typed = if pressed.is_ok() {
        let down = edge(hid, key, ButtonState::Down).await;
        if modifier == 0xe1 && down.is_ok() {
            tokio::time::sleep(Duration::from_millis(12)).await;
        }
        let up = edge(hid, key, ButtonState::Up).await;
        down.and(up)
    } else { pressed };
    let released = edge(hid, modifier, ButtonState::Up).await;
    // Indigo and the ordinary keyboard service have separate delivery queues.
    // Give iOS a release interval before the next plain key (notably * then 8,
    // which share a usage). Do not change the Command-V path or replay input.
    if modifier == 0xe1 && released.is_ok() && typed.is_ok() {
        tokio::time::sleep(Duration::from_millis(32)).await;
    }
    typed.and(released)
}

#[cfg(test)]
mod clipboard_tests {
    use idevice::core_device::{PasteboardEntry, PasteboardItem, PasteboardPayload, PasteboardSnapshot};

    fn sample() -> PasteboardSnapshot {
        let uti = "public.utf8-plain-text".to_string();
        PasteboardSnapshot {
            pasteboard_name: None,
            change_count: Some(42),
            items: vec![PasteboardItem {
                index: 0,
                types: vec![uti.clone()],
                data: vec![PasteboardEntry {
                    uti,
                    payload: PasteboardPayload::Inline("Café 👋".as_bytes().to_vec()),
                }],
            }],
        }
    }

    #[test]
    fn only_restore_our_exact_write() {
        let mut board = sample();
        assert!(board.owns_paste(41, "Café 👋"));
        assert!(!board.owns_paste(41, "another copy"));
        assert!(!board.owns_paste(40, "Café 👋"));
        assert!(!board.owns_paste(i64::MAX, "Café 👋"));
        board.change_count = Some(43); // A second copy, even of the identical text.
        assert!(!board.owns_paste(41, "Café 👋"));
        board.change_count = None;
        assert!(!board.owns_paste(41, "Café 👋"));
        assert!(!board.can_restore());
    }

    #[test]
    fn keep_every_representation_or_decline_before_writing() {
        let mut board = sample();
        board.items.clear();
        assert!(board.can_restore());
        board.items = sample().items;
        board.items[0].types.push("public.png".into());
        assert!(!board.can_restore());
        board.items[0].data.push(PasteboardEntry {
            uti: "public.png".into(),
            payload: PasteboardPayload::Inline(vec![0, 1, 2]),
        });
        assert!(board.can_restore());
        board.items[0].data[1].payload = PasteboardPayload::Promised { size: None };
        assert!(!board.can_restore());
        board.items[0].data[1].payload = PasteboardPayload::Inline(vec![0; 4194304]);
        assert!(!board.can_restore());
    }
}

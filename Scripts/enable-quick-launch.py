"""Patch only the disposable glide-pairing build tree."""
from pathlib import Path

src = Path('Rust/DeviceHubFFI/src')
protocol = src / 'protocol.rs'
text = protocol.read_text()
anchor = """    let mut next_capture = tokio::time::Instant::now();
    let result = 'probe: loop {"""
insert = """    let mut next_capture = tokio::time::Instant::now();
    // An adapter clone shares the authenticated tunnel. Keep the launch future
    // pinned across screenshots and drop it with the input loop on disconnect.
    let launch_adapter = adapter.clone();
    let launch_handshake = handshake.clone();
    let new_launch_worker = || quick_launch::serve(launch_adapter.clone(), launch_handshake.clone());
    let launches = new_launch_worker();
    tokio::pin!(launches);
    let result = 'probe: loop {"""
# Only the control loop services app launches. Geometry repair also watches cancellation.
select = """                (monitor, ready) = &mut foreground => {
                    foreground.set(monitor.next_change());
                    foreground_ready = ready;
                    invalidated = true;
                }"""
suspend = "            if invalidated && controls.suspend_input() {"
if any(text.count(token) != 1 for token in (anchor, select, suspend)):
    raise SystemExit('Unexpected screenshot loop')
text = text.replace(anchor, insert).replace(select, select + """
                _ = &mut launches, if !input_suspended => unreachable!("launch worker never completes"),""")
text = text.replace(suspend, suspend + """
                // This queue is independent of ControlGate. Drop its owner,
                // clear pending requests and only poll again after a fresh frame.
                launches.set(new_launch_worker());""")
(src / 'quick_launch.rs').write_bytes((Path(__file__).resolve().parents[1] / 'Patches/quick-launch.rs').read_bytes())
protocol.write_text(text + '\ninclude!("quick_launch.rs");\n')

# Attach the release acknowledgement inside the disposable native transport.
(src / 'key_completion.rs').write_bytes((Path(__file__).resolve().parents[1] / 'Patches/key-completion.rs').read_bytes())
session = src / 'session.rs'
def replace_once(text, before, after):
    if text.count(before) != 1:
        raise SystemExit('Unexpected keyboard path: ' + before)
    return text.replace(before, after)
text = replace_once(session.read_text(), '    Keyboard(KeyboardIntent),',
                    '    Keyboard(KeyboardIntent, Option<KeyCompletion>),')
text = replace_once(text, 'self.enqueue_input(generation, ControlCommand::Keyboard(intent), "keyboard_input")',
    '''let completion = if matches!(&intent, KeyboardIntent::Tap { .. }) {
            NEXT_KEY.lock().ok().and_then(|mut slot| slot.take())
        } else { None };
        self.enqueue_input(generation, ControlCommand::Keyboard(intent, completion), "keyboard_input")''')
session.write_text(text + '\ninclude!("key_completion.rs");\n')
text = protocol.read_text().replace('ControlCommand::Keyboard(_)', 'ControlCommand::Keyboard(_, _)')
text = replace_once(text, 'ControlCommand::Keyboard(KeyboardIntent::Tap { .. })',
                    'ControlCommand::Keyboard(KeyboardIntent::Tap { .. }, _)')
text = replace_once(text, 'ControlCommand::Keyboard(KeyboardIntent::Tap { usage: 4, modifiers: 0 })',
                    'ControlCommand::Keyboard(KeyboardIntent::Tap { usage: 4, modifiers: 0 }, None)')
text = replace_once(text, 'ControlCommand::Keyboard(intent) =>', 'ControlCommand::Keyboard(intent, completion) =>')
text = replace_once(text, 'handle_keyboard_intent_with_sink(intent, cleanup, &mut sink).await',
    '''if matches!(intent, KeyboardIntent::Tap { usage: 0x19, modifiers: 0x08 }) {
                paste_chord(indigo_hid).await?;
            } else if let KeyboardIntent::Tap { usage: key @ 0x04..=0x38, modifiers: 0x02 } = intent {
                modifier_chord(indigo_hid, 0xe1, u64::from(key)).await?;
            } else {
                handle_keyboard_intent_with_sink(intent, cleanup, &mut sink).await?;
            }
            if let Some(key) = completion { key.released(); }
            Ok(())''')
protocol.write_text(text)

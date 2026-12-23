const DISPLAY_INFO_SERVICE: &str = "com.apple.coredevice.deviceinfo";
const DISPLAY_INFO_FEATURE: &str = "com.apple.coredevice.feature.getdisplayinfo";

struct ProbeDisplayInfoClient(idevice::core_device::CoreDeviceServiceClient<Box<dyn idevice::ReadWrite>>);

impl RsdService for ProbeDisplayInfoClient {
    fn rsd_service_name() -> std::borrow::Cow<'static, str> {
        DISPLAY_INFO_SERVICE.into()
    }

    async fn from_stream(stream: Box<dyn idevice::ReadWrite>) -> Result<Self, IdeviceError> {
        Ok(Self(idevice::core_device::CoreDeviceServiceClient::new(stream).await?))
    }
}

#[derive(Debug, PartialEq, Eq)]
enum ProbeDisplay {
    Default,
    Active { id: String, orientation: Orientation },
    Unavailable,
}

impl ProbeDisplay {
    fn id(&self) -> Option<&str> {
        match self {
            Self::Active { id, .. } => Some(id),
            _ => None,
        }
    }

    fn orient(&self, mut state: OrientationState) -> OrientationState {
        if let Self::Active { orientation, .. } = self {
            state.orientation = orientation.clone();
        }
        state
    }
}

#[derive(serde::Deserialize)]
struct ProbeDisplayInfo {
    current: bool,
    displays: Vec<ProbeDisplayDescription>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProbeDisplayDescription {
    active: Option<bool>,
    primary: bool,
    backlight_state: String,
    unique_id: Option<String>,
    current_orientation: String,
    native_orientation: String,
    #[serde(rename = "type")]
    kind: plist::Dictionary,
}

impl ProbeDisplayInfo {
    fn selection(&self) -> ProbeDisplay {
        if !self.current {
            return ProbeDisplay::Unavailable;
        }

        let integrated = self.displays.iter().filter(|display| display.kind.contains_key("integrated"));
        // iOS 27.2.1 omits active on single-panel iPhones. Never infer
        // which panel to control when multiple integrated displays exist.
        let single = integrated.clone().count() == 1;
        let mut active = integrated.clone().filter(|display| {
            display.backlight_state != "off" && display.active.unwrap_or(
                single && display.primary && display.backlight_state == "activeOn"
            )
        });
        let display = if let Some(primary) = active.clone().find(|display| display.primary) {
            // Keep existing orientation behavior on single-panel phones.
            if single {
                return ProbeDisplay::Default;
            }
            primary
        } else {
            match (active.next(), active.next()) {
                (Some(display), None) => display,
                _ => return ProbeDisplay::Unavailable,
            }
        };

        let rotation = |value: &str| match value {
            "rot0" => Some(0),
            "rot90" => Some(1),
            "rot180" => Some(2),
            "rot270" => Some(3),
            _ => None,
        };
        let (Some(id), Some(current), Some(native)) = (
            display.unique_id.as_deref().filter(|id| !id.is_empty()),
            rotation(&display.current_orientation),
            rotation(&display.native_orientation),
        ) else {
            return ProbeDisplay::Unavailable;
        };
        let orientation = match (current + 4 - native) % 4 {
            0 => Orientation::Portrait,
            1 => Orientation::LandscapeRight,
            2 => Orientation::PortraitUpsideDown,
            _ => Orientation::LandscapeLeft,
        };
        ProbeDisplay::Active { id: id.to_owned(), orientation }
    }
}

fn probe_display_info_failed() -> PublicFailure {
    PublicFailure::new("display_info_failed", "screenshot", true,
        "Could not determine the active phone display.")
}

async fn read_probe_display(client: &mut Option<ProbeDisplayInfoClient>) -> Result<ProbeDisplay, PublicFailure> {
    let Some(client) = client else { return Ok(ProbeDisplay::Default) };
    let response = stage(Duration::from_secs(2), probe_display_info_failed(),
        client.0.invoke_with_plist_action(DISPLAY_INFO_FEATURE, plist::Dictionary::new(),
            "com.apple.coredevice.action.displayinfo")).await?;
    let info: ProbeDisplayInfo = plist::from_value(&response).map_err(|_| probe_display_info_failed())?;
    Ok(info.selection())
}

// The device exposes a touchscreen service for each integrated panel.
// Match its advertised product descriptor to the same ID used for capture.
fn probe_touch_surface(
    surfaces: &[idevice::core_device::HidSurface],
    display_id: &str,
) -> Option<u64> {
    let product = format!("CoreDevice touchscreen({display_id})");
    let mut matches = surfaces.iter().filter(|surface|
        surface.product.as_deref() == Some(&product)
            && surface.primary_usage_page == Some(13)
            && surface.primary_usage == Some(4));
    match (matches.next(), matches.next()) {
        (Some(surface), None) => Some(surface.service_id),
        _ => None,
    }
}

async fn open_probe_touch(
    hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,
    display: &ProbeDisplay,
) -> Result<Option<ProbeTouch>, PublicFailure> {
    let Some(id) = display.id() else { return Ok(None) };
    let surfaces = stage(INPUT_TIMEOUT, input_service_connection_failed(),
        hid.list_connected_services()).await?;
    let surface_id = probe_touch_surface(&surfaces, id).ok_or_else(|| PublicFailure::new(
        "display_touchscreen_unavailable", "touch_input", true,
        "The active display did not advertise a matching touchscreen.",
    ))?;
    Ok(Some(ProbeTouch { surface_id, contact: None }))
}

struct ProbeTouch {
    surface_id: u64,
    contact: Option<TouchPoint>,
}

impl ProbeTouch {
    async fn send(
        &mut self,
        hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,
        event: TouchEvent,
    ) -> Result<(), PublicFailure> {
        use idevice::core_device::{TouchContactState, build_touchscreen_report};
        let (point, next) = match (self.contact, event) {
            (None, TouchEvent::Down(point)) | (Some(_), TouchEvent::Move(point)) => (point, Some(point)),
            (Some(_), TouchEvent::Up(point)) | (Some(point), TouchEvent::Cancel) => (point, None),
            (None, TouchEvent::Cancel) => return Ok(()),
            _ => return Err(PublicFailure::new(
                "invalid_touch_sequence", "touch_input", false, "Invalid touchscreen contact sequence.",
            )),
        };
        let state = if next.is_some() { TouchContactState::Contact } else { TouchContactState::Release };
        hid.send_report(self.surface_id, build_touchscreen_report(state, point, None))
            .await.map_err(|error| classify_hid_error(error, "touch_input"))?;
        self.contact = next;
        Ok(())
    }

    async fn deliver(
        &mut self,
        hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,
        intent: TouchIntent,
    ) -> Result<(), PublicFailure> {
        let event = match intent {
            TouchIntent::Tap { x, y } => {
                let point = TouchPoint::new(x, y);
                self.send(hid, TouchEvent::Down(point)).await?;
                tokio::time::sleep(Duration::from_millis(34)).await;
                TouchEvent::Up(point)
            }
            TouchIntent::Down { x, y } => TouchEvent::Down(TouchPoint::new(x, y)),
            TouchIntent::Move { x, y } => TouchEvent::Move(TouchPoint::new(x, y)),
            TouchIntent::Up { x, y } => TouchEvent::Up(TouchPoint::new(x, y)),
            TouchIntent::Cancel => TouchEvent::Cancel,
        };
        self.send(hid, event).await
    }
}

// A competing capture can still own the service when an immediate retry runs.
// Bound each attempt and back off while the normal missing-frame path gates input.
fn capture_backoff(failures: u8, failure: PublicFailure) -> Result<Duration, PublicFailure> {
    if !failure.retryable || failures >= 5 {
        return Err(failure);
    }
    Ok(Duration::from_millis(100 << failures.min(3)))
}

// A timed-out reader may have a late reply in flight. Replace only that
// reader, keeping the paired session, HID and media connections intact.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GeometryReader { Display, Orientation }

type ProbeGeometry = (ProbeDisplay, OrientationState);

async fn read_live_geometry(
    info: &mut Option<ProbeDisplayInfoClient>,
    orientation: &mut OrientationServiceClient<Box<dyn idevice::ReadWrite>>,
) -> Result<ProbeGeometry, (GeometryReader, PublicFailure)> {
    let display = read_probe_display(info).await.map_err(|e| (GeometryReader::Display, e))?;
    let state = stage(Duration::from_secs(2), orientation_state_failed(),
        orientation.current_orientation()).await.map_err(|e| (GeometryReader::Orientation, e))?;
    Ok((display, state))
}

fn repair_blocked(input_suspended: bool, startup_repair: bool) -> bool {
    input_suspended && !startup_repair
}

fn resolve_live_geometry(
    read: Result<ProbeGeometry, (GeometryReader, PublicFailure)>,
    repair_blocked: bool,
    previous: &OrientationState,
) -> Result<(ProbeDisplay, OrientationState, Option<GeometryReader>), PublicFailure> {
    match read {
        Ok((display, state)) => {
            let after = display.orient(state);
            Ok((display, after, None))
        }
        // Caller gates startup and live repair separately. Unavailable discards
        // this screenshot and routes through the normal suspension/cleanup
        // path. The next poll cannot capture, so it only seeds fresh geometry.
        Err((reader, failure)) if failure.retryable && !repair_blocked =>
            Ok((ProbeDisplay::Unavailable, previous.clone(), Some(reader))),
        Err((_, failure)) => Err(failure),
    }
}

// Phone Probe: PNG capture and authenticated input share one owned session.
// The capture future is retained while input is serviced, never restarted by a tap.
async fn run_png_input_probe(
    readiness: &DeveloperReady,
    adapter: &mut tcp::handle::AdapterHandle,
    handshake: &mut RsdHandshake,
    emitter: &EventEmitter,
    mut controls: ControlGate,
    mut cancellation: tokio::sync::watch::Receiver<bool>,
) -> Result<(), PublicFailure> {
    for name in [UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE] {
        require_prepared_service(handshake, name)?;
    }
    emitter.phase(DhConnectionPhase::OpeningInput, DhSessionState::Connected)?;
    let mut universal_hid = stage(INPUT_TIMEOUT, input_service_connection_failed(),
        UniversalHidServiceClient::connect_rsd(adapter, handshake)).await?;
    let mut indigo_hid = stage(INPUT_TIMEOUT, input_service_connection_failed(),
        IndigoHidClient::connect_rsd(adapter, handshake)).await?;
    let mut orientation = stage(INPUT_TIMEOUT, orientation_service_connection_failed(),
        OrientationServiceClient::connect_rsd(adapter, handshake)).await?;
    let keyboard_service_id = stage(INPUT_TIMEOUT, input_service_connection_failed(),
        universal_hid.create_keyboard_service(&KeyboardServiceConfiguration::default())).await?;
    tokio::time::sleep(Duration::from_millis(300)).await;
    let mut screen = None;
    let supports_display_info = handshake.services.get(DISPLAY_INFO_SERVICE).is_some_and(|service|
        service.features.as_ref().is_none_or(|features| features.iter().any(|feature| feature == DISPLAY_INFO_FEATURE)));
    let mut display_info = if supports_display_info {
        Some(stage(INPUT_TIMEOUT, probe_display_info_failed(),
            ProbeDisplayInfoClient::connect_rsd(adapter, handshake)).await?)
    } else {
        None
    };
    // LINK-01: allow one transient reader failure before the first valid frame.
    // Never enable input from an inferred display or stale orientation.
    let mut startup_repair = true;
    let (mut display, initial_state) = loop {
        let read = tokio::select! {
            biased;
            _ = cancellation.changed() => return Ok(()),
            read = read_live_geometry(&mut display_info, &mut orientation) => read,
        };
        match read {
            Ok(pair) => break pair,
            Err((reader, failure)) if startup_repair && failure.retryable => {
                startup_repair = false;
                let repair = async {
                    match reader {
                        GeometryReader::Display => {
                            display_info = Some(stage(Duration::from_secs(2), probe_display_info_failed(),
                                ProbeDisplayInfoClient::connect_rsd(adapter, handshake)).await?);
                        }
                        GeometryReader::Orientation => {
                            orientation = stage(Duration::from_secs(2), orientation_service_connection_failed(),
                                OrientationServiceClient::connect_rsd(adapter, handshake)).await?;
                        }
                    }
                    Ok::<(), PublicFailure>(())
                };
                tokio::select! {
                    biased;
                    _ = cancellation.changed() => return Ok(()),
                    result = repair => result?,
                }
            }
            Err((_, failure)) => return Err(failure),
        }
    };
    let mut previous_orientation = display.orient(initial_state);
    let mut touch = open_probe_touch(&mut universal_hid, &display).await?;
    let mut input_suspended = true;
    let mut cleanup = InputCleanupState::default();
    let mut reopen_geometry = None;
    let mut capture_failures = 0;
    let mut next_capture = tokio::time::Instant::now();
    let result = 'probe: loop {
        if let Some(reader) = reopen_geometry.take() {
            let repair = async {
                match reader {
                    GeometryReader::Display => {
                        display_info = Some(stage(Duration::from_secs(2), probe_display_info_failed(),
                            ProbeDisplayInfoClient::connect_rsd(adapter, handshake)).await?);
                    }
                    GeometryReader::Orientation => {
                        orientation = stage(Duration::from_secs(2), orientation_service_connection_failed(),
                            OrientationServiceClient::connect_rsd(adapter, handshake)).await?;
                    }
                }
                Ok(())
            };
            tokio::select! {
                biased;
                _ = cancellation.changed() => break 'probe Ok(()),
                result = repair => if let Err(failure) = result { break 'probe Err(failure); },
            }
        }
        let capture_at = next_capture;
        let display_id = display.id().map(str::to_owned);
        let capture_enabled = display != ProbeDisplay::Unavailable;
        let reopen = capture_failures > 0;
        let capture = async {
            tokio::time::sleep_until(capture_at).await;
            if !capture_enabled {
                return Ok(None);
            }
            let attempt = async {
                // LINK-01: include first open in the cancellable capture budget.
                // Drop a failed channel before requesting another from the phone.
                if reopen { drop(screen.take()); }
                if screen.is_none() {
                    screen = Some(open_screenshot_service(readiness, adapter, handshake).await?);
                }
                let client = screen.as_mut().ok_or_else(screenshot_service_connection_failed)?;
                read_screenshot(client, display_id.as_deref()).await.map(Some)
            };
            tokio::time::timeout(Duration::from_secs(2), attempt).await
                .unwrap_or_else(|_| Err(screenshot_service_connection_failed()))
        };
        tokio::pin!(capture);
        loop {
            tokio::select! {
                biased;
                _ = cancellation.changed() => break 'probe Ok(()),
                command = controls.receive() => {
                    let Some(command) = command else {
                        break 'probe Err(PublicFailure::new("control_channel_closed",
                            "png_input", false, "The input channel closed."));
                    };
                    // The PNG runtime admits touch, keyboard and cleanup only.
                    if !png_input_command_allowed(&command) {
                        break 'probe Err(PublicFailure::new("unsupported_probe_command",
                            "png_input", false, "This runtime accepts touch, keyboard and cleanup."));
                    }
                    if input_suspended && !matches!(command, ControlCommand::ReleaseAllInput) {
                        continue;
                    }
                    let command = match (touch.as_mut(), command) {
                        (Some(touch), ControlCommand::Touch(intent)) => {
                            if let Err(failure) = touch.deliver(&mut universal_hid, intent).await {
                                break 'probe Err(failure);
                            }
                            continue;
                        }
                        (Some(touch), ControlCommand::ReleaseAllInput) => {
                            if let Err(failure) = touch.send(&mut universal_hid, TouchEvent::Cancel).await {
                                break 'probe Err(failure);
                            }
                            ControlCommand::ReleaseAllInput
                        }
                        (_, command) => command,
                    };
                    if let Err(failure) = handle_control_command(command, None, 0,
                        &mut universal_hid, keyboard_service_id, &mut indigo_hid,
                        &mut orientation, &mut cleanup).await {
                        break 'probe Err(failure);
                    }
                }
                outcome = &mut capture => {
                    let read = tokio::select! {
                        biased;
                        _ = cancellation.changed() => break 'probe Ok(()),
                        read = read_live_geometry(&mut display_info, &mut orientation) => read,
                    };
                    let (next_display, after, repair) = match resolve_live_geometry(
                        read, repair_blocked(input_suspended, startup_repair), &previous_orientation,
                    ) {
                        Ok(value) => value,
                        Err(failure) => break 'probe Err(failure),
                    };
                    if repair.is_some() { startup_repair = false; }
                    reopen_geometry = repair;
                    next_capture = tokio::time::Instant::now() + Duration::from_millis(65);
                    let display_changed = display != next_display;
                    let frame = match outcome {
                        Ok(frame) => {
                            if frame.is_some() { capture_failures = 0; }
                            frame.filter(|(_, dimensions)|
                                !display_changed && probe_orientation_matches(*dimensions, &previous_orientation, &after))
                        }
                        Err(failure) => {
                            match capture_backoff(capture_failures, failure) {
                                Ok(delay) => next_capture = tokio::time::Instant::now() + delay,
                                Err(failure) => break 'probe Err(failure),
                            }
                            capture_failures += 1;
                            None
                        }

                    };
                    if let Some((screenshot, dimensions)) = frame {
                        if let Err(failure) = publish_probe_screenshot(emitter, screenshot, dimensions, &after) {
                            break 'probe Err(failure);
                        }
                        startup_repair = false;
                        if input_suspended {
                            controls.enable_input();
                            if let Err(failure) = emitter.input_ready() {
                                break 'probe Err(failure);
                            }
                            input_suspended = false;
                        }
                    } else if controls.suspend_input() {
                        input_suspended = true;
                        if let Err(failure) = emitter.input_suspended() {
                            break 'probe Err(failure);
                        }
                        if let Some(touch) = touch.as_mut() {
                            if let Err(failure) = touch.send(&mut universal_hid, TouchEvent::Cancel).await {
                                break 'probe Err(failure);
                            }
                        }
                        if let Err(failure) = release_all_inputs_bounded(
                            &mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid,
                        ).await {
                            break 'probe Err(failure);
                        }
                    }
                    if display_changed {
                        touch = match open_probe_touch(&mut universal_hid, &next_display).await {
                            Ok(touch) => touch,
                            Err(failure) => break 'probe Err(failure),
                        };
                        display = next_display;
                    }
                    previous_orientation = after;
                    break;
                }
            }
        }
    };
    if let Some(touch) = touch.as_mut() {
        let _ = tokio::time::timeout(INPUT_CLEANUP_TIMEOUT,
            touch.send(&mut universal_hid, TouchEvent::Cancel)).await;
    }
    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;
    result
}

fn publish_probe_screenshot(
    emitter: &EventEmitter,
    screenshot: Vec<u8>,
    dimensions: crate::png::PngDimensions,
    after: &OrientationState,
) -> Result<(), PublicFailure> {
    let mut geometry = DhDisplayGeometry {
        pixel_width: dimensions.width,
        pixel_height: dimensions.height,
        orientation: DhOrientation::Unknown as u32,
        non_flat_orientation: DhOrientation::Unknown as u32,
        orientation_locked: 0,
        reserved: [0; 7],
    };
    update_geometry_orientation(&mut geometry, after)?;
    emitter.display_geometry(geometry)?;
    emitter.screenshot(screenshot, dimensions)?;
    emitter.phase(DhConnectionPhase::Ready, DhSessionState::Connected)
}

fn probe_orientation_matches(
    dimensions: crate::png::PngDimensions,
    before: &OrientationState,
    after: &OrientationState,
) -> bool {
    let Ok(before_orientation) = effective_orientation(&before.orientation, &before.non_flat_orientation) else {
        return false;
    };
    let Ok(after_orientation) = effective_orientation(&after.orientation, &after.non_flat_orientation) else {
        return false;
    };
    let landscape = matches!(after_orientation, DhOrientation::LandscapeLeft | DhOrientation::LandscapeRight);
    before_orientation == after_orientation
        && if landscape { dimensions.width > dimensions.height } else { dimensions.width < dimensions.height }
}

fn png_input_command_allowed(command: &ControlCommand) -> bool {
    matches!(command, ControlCommand::Touch(_) | ControlCommand::Keyboard(_) |
                     ControlCommand::HardwareButton(crate::model::HardwareButtonIntent {
                         button: DhHardwareButton::Home, phase: DhButtonPhase::Tap
                     }) | ControlCommand::ReleaseAllInput)
}

#[cfg(test)]
mod png_input_tests {
    use super::*;
    #[test]
    fn first_frame_geometry_retry_never_publishes_an_unverified_display() {
        let baseline = OrientationState { orientation: Orientation::Portrait,
            non_flat_orientation: Orientation::Portrait, locked: false };
        for (reader, failure) in [(GeometryReader::Display, probe_display_info_failed()),
                                  (GeometryReader::Orientation, orientation_state_failed())] {
            let retry = |suspended, available, error| resolve_live_geometry(
                Err((reader, error)), repair_blocked(suspended, available), &baseline);
            let (display, _, reopen) = retry(true, true, failure).unwrap();
            assert_eq!(display, ProbeDisplay::Unavailable);
            assert_eq!(reopen, Some(reader));
            assert!(retry(true, false, failure).is_err());
            assert!(retry(false, false, failure).is_ok());
            assert!(retry(true, true, PublicFailure { retryable: false, ..failure }).is_err());
        }
    }

    #[test]
    fn capture_retry_is_bounded_and_skips_permanent_failures() {
        let busy = screenshot_service_connection_failed();
        for (n, delay) in [100, 200, 400, 800, 800].into_iter().enumerate() {
            assert_eq!(capture_backoff(n as u8, busy).unwrap(), Duration::from_millis(delay));
        }
        assert!(capture_backoff(5, busy).is_err());
        assert!(capture_backoff(0, PublicFailure { retryable: false, ..busy }).is_err());
    }

    #[test]
    fn single_panel_without_active_requires_lit_primary_display() {
        let mut info: ProbeDisplayInfo = serde_json::from_str(r#"{
            "current":true,"displays":[
              {"primary":true,"backlightState":"activeOn","currentOrientation":"rot0",
               "nativeOrientation":"rot0","type":{"integrated":{}}},
              {"primary":false,"backlightState":"off","currentOrientation":"rot0",
               "nativeOrientation":"rot0","type":{"wireless":{}}}
            ]}"#).unwrap();
        assert_eq!(info.selection(), ProbeDisplay::Default);
        info.displays[0].active = Some(false);
        assert_eq!(info.selection(), ProbeDisplay::Unavailable);
        info.displays[0].active = None;
        info.displays[0].backlight_state = "off".into();
        assert_eq!(info.selection(), ProbeDisplay::Unavailable);
        info.displays[0].backlight_state = "activeOn".into();
        info.displays[1].kind = info.displays[0].kind.clone();
        assert_eq!(info.selection(), ProbeDisplay::Unavailable);
    }

    #[test]
    fn selects_the_touchscreen_for_the_captured_display() {
        fn touchscreen(id: &str, service_id: u64) -> idevice::core_device::HidSurface {
            idevice::core_device::HidSurface {
                service_id,
                product: Some(format!("CoreDevice touchscreen({id})")),
                primary_usage: Some(4),
                primary_usage_page: Some(13),
            }
        }

        let mut surfaces = vec![touchscreen("inner", 308), touchscreen("cover", 401)];
        assert_eq!(probe_touch_surface(&surfaces, "inner"), Some(308));
        assert_eq!(probe_touch_surface(&surfaces, "cover"), Some(401));
        assert_eq!(probe_touch_surface(&surfaces, "inactive"), None);
        surfaces.push(touchscreen("inner", 509));
        assert_eq!(probe_touch_surface(&surfaces, "inner"), None);
    }

    #[test]
    fn follows_the_active_integrated_display_on_fold_and_unfold() {
        let mut info = ProbeDisplayInfo {
            current: true,
            displays: vec![
                ProbeDisplayDescription {
                    active: Some(true),
                    primary: true,
                    backlight_state: "activeOn".into(),
                    unique_id: Some("outer".into()),
                    current_orientation: "rot0".into(),
                    native_orientation: "rot0".into(),
                    kind: plist::Dictionary::from_iter([("integrated", plist::Value::Boolean(true))]),
                },
                ProbeDisplayDescription {
                    active: Some(false),
                    primary: false,
                    backlight_state: "off".into(),
                    unique_id: Some("inner".into()),
                    current_orientation: "rot90".into(),
                    native_orientation: "rot0".into(),
                    kind: plist::Dictionary::from_iter([("integrated", plist::Value::Boolean(true))]),
                },
            ],
        };

        assert_eq!(info.selection(), ProbeDisplay::Active {
            id: "outer".into(), orientation: Orientation::Portrait,
        });
        info.displays[0].backlight_state = "off".into();
        assert_eq!(info.selection(), ProbeDisplay::Unavailable);
        info.displays[1].active = Some(true);
        info.displays[1].backlight_state = "activeOn".into();
        assert_eq!(info.selection(), ProbeDisplay::Active {
            id: "inner".into(), orientation: Orientation::LandscapeRight,
        });
        info.displays[1].active = Some(false);
        info.displays[0].backlight_state = "activeOn".into();
        assert_eq!(info.selection().id(), Some("outer"));
        info.displays.pop();
        assert_eq!(info.selection(), ProbeDisplay::Default);
        info.current = false;
        assert_eq!(info.selection(), ProbeDisplay::Unavailable);
    }

    #[test]
    fn transient_geometry_read_discards_capture_and_requires_a_new_baseline() {
        let portrait = OrientationState { orientation: Orientation::Portrait,
            non_flat_orientation: Orientation::Portrait, locked: false };
        let landscape = OrientationState { orientation: Orientation::LandscapeLeft,
            non_flat_orientation: Orientation::LandscapeLeft, locked: false };
        for (reader, failure) in [(GeometryReader::Display, probe_display_info_failed()),
                                  (GeometryReader::Orientation, orientation_state_failed())] {
            let (display, previous, repair) = resolve_live_geometry(
                Err((reader, failure)), false, &portrait).unwrap();
            assert_eq!(display, ProbeDisplay::Unavailable);
            assert_eq!(repair, Some(reader));
            // No second repair while waiting for a valid baseline.
            assert!(resolve_live_geometry(Err((reader, failure)), true, &previous).is_err());
            assert!(resolve_live_geometry(Err((reader, PublicFailure { retryable: false, ..failure })),
                false, &previous).is_err());
            let (fresh, baseline, repair) = resolve_live_geometry(
                Ok((ProbeDisplay::Default, landscape.clone())), true, &previous).unwrap();
            assert_ne!(fresh, display);
            assert_eq!(repair, None);
            let wide = crate::png::PngDimensions { width: 2400, height: 1000 };
            assert!(!probe_orientation_matches(wide, &baseline, &portrait));
            assert!(probe_orientation_matches(wide, &baseline, &landscape));
        }
    }

    #[test]
    fn screenshot_requires_stable_orientation_and_matching_dimensions() {
        fn state(orientation: Orientation) -> OrientationState {
            OrientationState {
                orientation: orientation.clone(),
                non_flat_orientation: orientation,
                locked: false,
            }
        }
        let left = state(Orientation::LandscapeLeft);
        let right = state(Orientation::LandscapeRight);
        let portrait = state(Orientation::Portrait);
        let wide = crate::png::PngDimensions { width: 2400, height: 1000 };
        let tall = crate::png::PngDimensions { width: 1000, height: 2400 };
        assert!(probe_orientation_matches(wide, &left, &left));
        assert!(probe_orientation_matches(wide, &right, &right));
        assert!(probe_orientation_matches(tall, &portrait, &portrait));
        assert!(!probe_orientation_matches(wide, &left, &right));
        assert!(!probe_orientation_matches(wide, &portrait, &portrait));
        assert!(!probe_orientation_matches(tall, &right, &right));
    }

    #[test]
    fn admits_gestures_keyboard_cleanup_but_not_video() {
        for intent in [TouchIntent::Down { x: 1, y: 2 }, TouchIntent::Move { x: 2, y: 3 },
                       TouchIntent::Up { x: 2, y: 3 }, TouchIntent::Cancel, TouchIntent::Tap { x: 1, y: 2 }] {
            assert!(png_input_command_allowed(&ControlCommand::Touch(intent)));
        }
        assert!(png_input_command_allowed(&ControlCommand::Keyboard(KeyboardIntent::Tap { usage: 4, modifiers: 0 })));
        assert!(png_input_command_allowed(&ControlCommand::ReleaseAllInput));
        assert!(!png_input_command_allowed(&ControlCommand::VideoNegotiation));
        assert!(!png_input_command_allowed(&ControlCommand::Rotate(RotationIntent::Left)));
        assert!(!png_input_command_allowed(&ControlCommand::VideoControlDatagram(crate::model::VideoControlDatagram { bytes: vec![] })));
    }
}

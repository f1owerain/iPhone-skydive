# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import difflib
import hashlib
import json
import argparse
from pathlib import Path

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description='Regenerate the pinned transport patch from a pristine upstream checkout.')
parser.add_argument('--reference', type=Path, required=True, help='Unmodified checkout at the revision in dependencies.json')
reference = parser.parse_args().reference.resolve()
prefix = 'Packages/DeviceHubKit/Sources/'
changes = {}

path = prefix + 'DeviceHubMedia/DeviceHubMedia.swift'
original = (reference / path).read_text()
addition = '''

/// Phone Probe's bounded diagnostics and explicit decoder-selection experiment.
/// Selection is captured when each decoder is created; authentication is unchanged.
public final class MediaFailureProbe: @unchecked Sendable {
    public static let shared = MediaFailureProbe()

    public enum DecoderMode: String, Codable, Sendable {
        case systemDefault, softwareOnly
    }

    public struct DecoderConfiguration: Codable, Equatable, Sendable {
        public let requestedMode: DecoderMode
        public let hardwareAccelerated: Bool?
        public let hardwareQueryStatus: Int32
    }

    public enum Source: String, Codable, Sendable {
        case videoToolbox, decoderSubmission, decoderOutput, missingConfiguration
        case nativeVideoFailure, nativeBufferSaturated, nativeInvalidAccessUnit, nativeInvalidConfiguration
        case nativeInvalidSequence, nativeMissingConfiguration, nativeMultipleConsumers
        case videoStreamEnded, frameStreamEnded
        case videoConsumerFailure, frameConsumerFailure
    }

    public struct Event: Codable, Equatable, Sendable {
        public let sequence: Int
        public let source: Source
        public let detail: String?
        public let status: Int32?
        public let nativeCode: String?
        public let nativeStage: String?
    }

    private let lock = NSLock()
    private var sequence = 0
    private var entries: [(UUID, Event)] = []
    private var selectedMode: DecoderMode = .systemDefault
    private var configurations: [(UUID, DecoderConfiguration)] = []
    public init() {}

    public var decoderMode: DecoderMode {
        get { lock.withLock { selectedMode } }
        set { lock.withLock { selectedMode = newValue } }
    }

    public func recordConfiguration(generation: SessionGeneration, mode: DecoderMode,
                                    hardwareAccelerated: Bool?, queryStatus: Int32) {
        lock.withLock {
            configurations.append((generation.rawValue, DecoderConfiguration(requestedMode: mode,
                hardwareAccelerated: hardwareAccelerated, hardwareQueryStatus: queryStatus)))
            if configurations.count > 16 { configurations.removeFirst(configurations.count - 16) }
        }
    }

    public func decoderConfigurations(generation: SessionGeneration) -> [DecoderConfiguration] {
        lock.withLock { configurations.filter { $0.0 == generation.rawValue }.map { $0.1 } }
    }

    public func record(generation: SessionGeneration, source: Source,
                       error: MediaDecoderError? = nil, status: Int32? = nil,
                       nativeCode: String? = nil, nativeStage: String? = nil) {
        lock.withLock {
            sequence += 1
            // MediaDecoderError is a closed vocabulary with no payload strings.
            let detail = error.map { String(describing: $0) }
            entries.append((generation.rawValue,
                Event(sequence: sequence, source: source, detail: detail, status: status,
                      nativeCode: nativeCode, nativeStage: nativeStage)))
            if entries.count > 32 { entries.removeFirst(entries.count - 32) }
        }
    }

    public func snapshot(generation: SessionGeneration) -> [Event] {
        lock.withLock { entries.filter { $0.0 == generation.rawValue }.map { $0.1 } }
    }
}
'''
changes[path] = (original, original.rstrip() + '\n' + addition)

path = prefix + 'DeviceHubTransport/RemoteSessionMediaOperation.swift'
original = (reference / path).read_text()
modified = original.replace('''                    else {
                        throw DeviceHubError.decoderFailed''', '''                    else {
                        MediaFailureProbe.shared.record(generation: generation, source: .missingConfiguration)
                        throw DeviceHubError.decoderFailed''')
modified = modified.replace('''                case .failed:
                    throw''', '''                case let .failed(failure):
                    switch failure.reason {
                    case .bufferSaturated:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeBufferSaturated)
                    case .invalidAccessUnit:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeInvalidAccessUnit)
                    case .invalidConfiguration:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeInvalidConfiguration)
                    case .invalidSequence:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeInvalidSequence)
                    case .missingConfiguration:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeMissingConfiguration)
                    case .multipleConsumers:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeMultipleConsumers)
                    case let .native(native):
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeVideoFailure,
                            nativeCode: native.code, nativeStage: native.stage)
                    }
                    throw''')
modified = modified.replace('''            throw DeviceHubError.decoderFailed
        } catch is CancellationError''', '''            MediaFailureProbe.shared.record(generation: generation, source: .videoStreamEnded)
            throw DeviceHubError.decoderFailed
        } catch is CancellationError''')
needle = '''        } catch let error as MediaDecoderError {
            await terminateForMediaFailure('''
assert modified.count(needle) == 2
modified = modified.replace(needle, '''        } catch let error as MediaDecoderError {
            MediaFailureProbe.shared.record(generation: generation, source: .decoderSubmission, error: error)
            await terminateForMediaFailure(''', 1)
modified = modified.replace(needle, '''        } catch let error as MediaDecoderError {
            MediaFailureProbe.shared.record(generation: generation, source: .decoderOutput, error: error)
            await terminateForMediaFailure(''', 1)
needle = '''        } catch {
            await terminateForMediaFailure(.decoderFailed)'''
assert modified.count(needle) == 2
modified = modified.replace(needle, '''        } catch {
            MediaFailureProbe.shared.record(generation: generation, source: .videoConsumerFailure)
            await terminateForMediaFailure(.decoderFailed)''', 1)
modified = modified.replace(needle, '''        } catch {
            MediaFailureProbe.shared.record(generation: generation, source: .frameConsumerFailure)
            await terminateForMediaFailure(.decoderFailed)''', 1)
modified = modified.replace('''            await terminateForMediaFailure(.decoderFailed)
        } catch is CancellationError''', '''            MediaFailureProbe.shared.record(generation: generation, source: .frameStreamEnded)
            await terminateForMediaFailure(.decoderFailed)
        } catch is CancellationError''')
changes[path] = (original, modified)

path = prefix + 'DeviceHubMedia/HEVCVideoDecoder.swift'
original = (reference / path).read_text()
modified = original.replace('''        guard status == noErr else {
            DeviceHubMediaTrace.emit(''', '''        guard status == noErr else {
            MediaFailureProbe.shared.record(generation: generation, source: .videoToolbox,
                error: mediaSystemError(operation: .submitFrame, status: status), status: status)
            DeviceHubMediaTrace.emit(''', 1)
modified = modified.replace('''        guard creationStatus == noErr, let session else {
            throw''', '''        guard creationStatus == noErr, let session else {
            MediaFailureProbe.shared.record(generation: generation, source: .videoToolbox,
                error: mediaSystemError(operation: .createDecompressionSession, status: creationStatus),
                status: creationStatus)
            throw''', 1)
modified = modified.replace('''        guard status == noErr else {
            fail(''', '''        guard status == noErr else {
            MediaFailureProbe.shared.record(generation: metadata.generation, source: .videoToolbox,
                error: mediaSystemError(operation: .completeFrame, status: status), status: status)
            fail(''', 1)
modified = modified.replace('''        guard conversionStatus == noErr, let image else {
            fail(''', '''        guard conversionStatus == noErr, let image else {
            MediaFailureProbe.shared.record(generation: metadata.generation, source: .videoToolbox,
                error: mediaSystemError(operation: .createImage, status: conversionStatus),
                status: conversionStatus)
            fail(''', 1)
assert modified.count('MediaFailureProbe.shared.record') == 4
modified = modified.replace('''    private let generation: SessionGeneration
''', '''    private let generation: SessionGeneration
    private let decoderMode: MediaFailureProbe.DecoderMode
''', 1)
modified = modified.replace('''        self.generation = generation
''', '''        self.generation = generation
        self.decoderMode = MediaFailureProbe.shared.decoderMode
''', 1)
modified = modified.replace('''        var session: VTDecompressionSession?
''', '''        let specification: CFDictionary? = decoderMode == .softwareOnly
            ? [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder:
                NSNumber(value: false)] as CFDictionary : nil
        var session: VTDecompressionSession?
''', 1)
modified = modified.replace('''            decoderSpecification: nil,
''', '''            decoderSpecification: specification,
''', 1)
modified = modified.replace('''        let propertyStatus = VTSessionSetProperty(
''', '''        var hardwareValue: CFTypeRef?
        let hardwareQueryStatus = VTSessionCopyProperty(session,
            key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: kCFAllocatorDefault, valueOut: &hardwareValue)
        let hardwareAccelerated = hardwareQueryStatus == noErr
            ? (hardwareValue as? NSNumber)?.boolValue : nil
        MediaFailureProbe.shared.recordConfiguration(generation: generation, mode: decoderMode,
            hardwareAccelerated: hardwareAccelerated, queryStatus: hardwareQueryStatus)
        // A software experiment must never silently run on a confirmed hardware decoder.
        if decoderMode == .softwareOnly && hardwareAccelerated == true {
            VTDecompressionSessionInvalidate(session)
            throw MediaDecoderError.systemFailure(.createDecompressionSession, .unsupportedFormat)
        }

        let propertyStatus = VTSessionSetProperty(
''', 1)
changes[path] = (original, modified)

# Build 9 adds a separate, bounded PNG observation operation. The existing
# one-shot screenshot and video/input operations retain their semantics.
def change(path, replacements):
    if path in changes:
        original, modified = changes[path]
    else:
        original = modified = (reference / path).read_text()
    for before, after in replacements:
        assert modified.count(before) == 1, (path, before[:100])
        modified = modified.replace(before, after, 1)
    changes[path] = (original, modified)

change('Rust/DeviceHubFFI/include/device_hub_ffi.h', [(
    '#define DH_REMOTE_OPERATION_PAIR_VERIFY ((DhRemoteOperation)3)',
    '#define DH_REMOTE_OPERATION_PAIR_VERIFY ((DhRemoteOperation)3)\n'
    '// Phone Probe: bounded PNG observation with authenticated tap input.\n'
    '#define DH_REMOTE_OPERATION_SCREENSHOT_PROBE ((DhRemoteOperation)4)')])
change('Rust/DeviceHubFFI/src/abi.rs', [(
    '    PairVerify = 3,',
    '    PairVerify = 3,\n    /// Phone Probe: bounded PNG observation with tap input, without video.\n    ScreenshotProbe = 4,')])
change('Rust/DeviceHubFFI/src/model.rs', [(
    'pub(crate) enum RemoteMode {\n    Screenshot,',
    'pub(crate) enum RemoteMode {\n    ScreenshotProbe,\n    Screenshot,'), (
    '            value if value == crate::abi::DhRemoteOperation::Screenshot as u32 => {',
    '''            value if value == crate::abi::DhRemoteOperation::ScreenshotProbe as u32 => {
                if !offer.is_empty() {
                    return Err(ValidationError::new(
                        "Screenshot probes must not include a video negotiator offer.",
                    ));
                }
                RemoteMode::ScreenshotProbe
            }
            value if value == crate::abi::DhRemoteOperation::Screenshot as u32 => {'''), (
    '    fn matching_auth_tag() -> [u8; 6] {',
    '''    #[test]
    fn screenshot_probe_preserves_authentication_and_rejects_media_offers() {
        let mode = crate::abi::DhRemoteOperation::ScreenshotProbe as u32;
        let tag = matching_auth_tag();
        assert!(matches!(copy_remote_operation(mode, &tag, &[]).unwrap().mode,
                         RemoteMode::ScreenshotProbe));
        assert!(copy_remote_operation(mode, &[3; 6], &[]).is_err());
        assert!(copy_remote_operation(mode, &tag, b"unexpected-media-offer").is_err());
    }

    fn matching_auth_tag() -> [u8; 6] {''')])
change('Rust/DeviceHubFFI/src/session.rs', [(
    'if matches!(&operation.mode, crate::model::RemoteMode::ControlStream)',
    'if matches!(&operation.mode, crate::model::RemoteMode::ControlStream | crate::model::RemoteMode::ScreenshotProbe)')])
change('Rust/DeviceHubFFI/src/protocol.rs', [(
    '        RemoteMode::Screenshot => {',
    '''        RemoteMode::ScreenshotProbe => {
            let cancellation = cancellation.ok_or_else(|| PublicFailure::new(
                "invalid_state", "png_input", false, "Missing owned cancellation channel."))?;
            run_png_input_probe(&readiness, &mut adapter, &mut handshake, &emitter,
                                controls, cancellation).await
        }
        RemoteMode::Screenshot => {'''), (
    'fn nonzero_video_ssrc(identifier: uuid::Uuid) -> u32 {',
    (root / 'Patches/png-input-loop.rs').read_text() + '\nfn nonzero_video_ssrc(identifier: uuid::Uuid) -> u32 {'), (
    '    emitter.screenshot(screenshot, dimensions)\n}',
    '    emitter.screenshot(screenshot, dimensions)?;\n    Ok(dimensions)\n}'), (
    '    emitter: &EventEmitter,\n) -> Result<(), PublicFailure> {\n    emitter.phase(\n        DhConnectionPhase::CapturingScreenshot,',
    '    emitter: &EventEmitter,\n) -> Result<crate::png::PngDimensions, PublicFailure> {\n    emitter.phase(\n        DhConnectionPhase::CapturingScreenshot,'), (
    '                        &video_udp,\n                        VIDEO_SENDER_PORT,',
    '                        Some(&video_udp),\n                        VIDEO_SENDER_PORT,'), (
    '    video_udp: &tcp::handle::UdpSocketHandle,\n    remote_video_port: u16,',
    '    video_udp: Option<&tcp::handle::UdpSocketHandle>,\n    remote_video_port: u16,'), (
    '        ControlCommand::VideoControlDatagram(datagram) => video_udp\n            .send_to',
    '        ControlCommand::VideoControlDatagram(datagram) => video_udp\n            .ok_or_else(video_control_delivery_failed)?\n            .send_to')])
change('Sources/DeviceHubLive/DeviceHubNativeInputMarshaller.swift', [(
    '    case controlStream\n    case pairVerify',
    '    case controlStream\n    case pairVerify\n    case screenshotProbe'), (
    '        case .pairVerify:\n            DH_REMOTE_OPERATION_PAIR_VERIFY',
    '        case .pairVerify:\n            DH_REMOTE_OPERATION_PAIR_VERIFY\n        case .screenshotProbe:\n            DH_REMOTE_OPERATION_SCREENSHOT_PROBE'), (
    '        case .pairVerify:\n            false',
    '        case .pairVerify, .screenshotProbe:\n            false')])
change('Sources/DeviceHubLive/DeviceHubNativeSessionClient.swift', [(
    'static func deviceHubLive() throws -> Self {\n        try DeviceHubNativeSessionFactory(environment: .live).client',
    'static func deviceHubLive(probeScreenshots: Bool = false) throws -> Self {\n        try DeviceHubNativeSessionFactory(environment: .live, probeScreenshots: probeScreenshots).client'), (
    '        case pairVerify(NativeRemoteSessionRequest)',
    '        case pairVerify(NativeRemoteSessionRequest)\n        case screenshotProbe(NativeRemoteSessionRequest)'), (
    '            case let .pairVerify(request):\n                request.generation',
    '            case let .pairVerify(request), let .screenshotProbe(request):\n                request.generation'), (
    '            case let .pairVerify(request):\n                try await executor.createRemote(',
    '            case let .screenshotProbe(request):\n                try await executor.createRemote(request, operation: .screenshotProbe)\n            case let .pairVerify(request):\n                try await executor.createRemote('), (
    '    private let environment: Environment',
    '    private let environment: Environment\n    private let probeScreenshots: Bool'), (
    '    init(environment: Environment) throws {',
    '    init(environment: Environment, probeScreenshots: Bool = false) throws {\n        self.probeScreenshots = probeScreenshots'), (
    '    ) async throws(NativeSessionFailure) -> NativeSession {\n        let relay = DeviceHubNativeSessionRelay()',
    '    ) async throws(NativeSessionFailure) -> NativeSession {\n        if probeScreenshots {\n            return try await makeControlOnlySession(.screenshotProbe(request))\n        }\n        let relay = DeviceHubNativeSessionRelay()')])

# Skydive uses the screenshot probe. Both DeviceHub session constructors
# already pass nil for the receiver. Keep the transport's rejection path for unexpected video events.
live = 'Sources/DeviceHubLive/'
client = live + 'DeviceHubNativeSessionClient.swift'
original, source = changes[client]
assert source.count('            avConference: nil,\n') == 2
source = source.replace('            avConference: nil,\n', '')
source = source.replace('        avConference: DeviceHubAVConferenceSession?,\n', '')
source = source.replace('            avConference: avConference,\n', '')
source = source.replace('bind(relay, context: context, executor: executor)', 'bind(relay, executor: executor)')
source = source.replace('        context: DeviceHubNativeCallbackContext,\n        executor:', '        executor:')
source = source[:source.index('            receiverEvent:')] + source[source.index('            videoControl:'):]
changes[client] = (original, source)

# The relay also lives in the receiver file. Retain only the transport callbacks.
relay = live + 'DeviceHubAVConferenceSession.swift'
original = (reference / relay).read_text()
source = 'import Foundation\n\n' + original[original.index('final class DeviceHubNativeSessionRelay:'):original.index('    typealias ReceiverEventHandler')]
source += original[original.index('    typealias VideoNegotiationHandler'):original.index('    func receive(')]
source += original[original.index('    func sendVideoControl('):original.index('/// Serial, single-use')].rstrip() + '\n'
source = ''.join(line for line in source.splitlines(keepends=True) if 'receiverEvent' not in line)
changes[relay] = (original, source)

context = live + 'DeviceHubNativeCallbackContext.swift'
original = (reference / context).read_text()
source = original[:original.index('/// Reduces an AVConference')].rstrip() + '\n'
source = source[:source.index('    func handleReceiverEvent(')] + source[source.index('    func beginClosing('):]
source = source[:source.index('    private func handleDatagram(')] + source[source.index('    private func handleConfiguration('):]
source = source.replace('case let .datagram(datagram):\n            handleDatagram(datagram)',
                        'case .datagram:\n            fail(videoDatagramFailure)')
source = source[:source.index('        case let .videoNegotiationAnswer')] + '''        case .videoNegotiationAnswer:
            relay.completeVideoNegotiation(succeeded: false)
            fail(NativeSessionFailure(
                code: "video_receiver_rejected",
                stage: "video_negotiation",
                retryable: false
            ))
        }
    }

''' + source[source.index('    func handleMedia('):]
changes[context] = (original, source)
for path in (context, live + 'DeviceHubNativeSessionExecutor.swift'):
    original = (reference / path).read_text()
    source = changes.get(path, (original, original))[1]
    source = source.replace('avConference != nil || videoBridge != nil', 'videoBridge != nil')
    source = source.replace('AVConference callback queue', 'callback queue')
    for line in (
        'import DeviceHubPrivateMedia',
        '    private let avConference: DeviceHubAVConferenceSession?',
        '        avConference: DeviceHubAVConferenceSession? = nil,',
        '        avConference: DeviceHubAVConferenceSession?,',
        '        self.avConference = avConference',
        '        avConference?.invalidate()',
    ):
        source = source.replace(line + '\n', '')
    assert 'avConference' not in source
    changes[path] = (original, source)

# Keep screenshot geometry and native input readiness in sync with the PNG loop.
# The generated patch is the build artifact; this code and png-input-loop.rs
# are the source used to recreate it.
change('Rust/DeviceHubFFI/include/device_hub_ffi.h', [
    ('''#define DH_EVENT_INPUT_READY ((DhEventKind)18)
#define DH_EVENT_DISPLAY_GEOMETRY ((DhEventKind)19)

typedef uint32_t DhRemoteOperation;
''',
     '''#define DH_EVENT_INPUT_READY ((DhEventKind)18)
#define DH_EVENT_DISPLAY_GEOMETRY ((DhEventKind)19)
#define DH_EVENT_INPUT_SUSPENDED ((DhEventKind)20)

typedef uint32_t DhRemoteOperation;
'''),
])

change('Rust/DeviceHubFFI/src/abi.rs', [
    ('''    /// `display_geometry` contains device-reported orientation and pixel geometry.
    DisplayGeometry = 19,
}

''',
     '''    /// `display_geometry` contains device-reported orientation and pixel geometry.
    DisplayGeometry = 19,
    /// Screenshot geometry is temporarily untrusted. Native input is suspended.
    InputSuspended = 20,
}

'''),
])

change('Rust/DeviceHubFFI/src/session.rs', [
    ('''    },
    InputReady,
    DisplayGeometry(DhDisplayGeometry),
    Completed,
''',
     '''    },
    InputReady,
    InputSuspended,
    DisplayGeometry(DhDisplayGeometry),
    Completed,
'''),
    ('''pub(crate) struct ControlGate {
    receiver: mpsc::Receiver<ControlCommand>,
    input_ready: Arc<AtomicBool>,
    video_control_ready: Arc<AtomicBool>,
    video_negotiation_pending: Arc<AtomicBool>,
''',
     '''pub(crate) struct ControlGate {
    receiver: mpsc::Receiver<ControlCommand>,
    input_ready: Arc<StdMutex<bool>>,
    video_control_ready: Arc<AtomicBool>,
    video_negotiation_pending: Arc<AtomicBool>,
'''),
    ('''impl ControlGate {
    pub(crate) fn enable_input(&self) {
        self.input_ready.store(true, Ordering::Release);
    }

''',
     '''impl ControlGate {
    pub(crate) fn enable_input(&self) {
        *self.input_ready.lock().unwrap() = true;
    }

    pub(crate) fn suspend_input(&mut self) -> bool {
        // Admission holds the same lock through enqueue, so after this point no
        // old input can slip back into the queue while we discard it.
        let mut ready = self.input_ready.lock().unwrap();
        if !std::mem::replace(&mut *ready, false) {
            return false;
        }
        while self.receiver.try_recv().is_ok() {}
        true
    }

'''),
    ('''}

impl Drop for ControlGate {
    fn drop(&mut self) {
        self.input_ready.store(false, Ordering::Release);
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
''',
     '''}

#[cfg(test)]
mod input_suspension_tests {
    use super::*;

    #[test]
    fn suspension_discards_pre_rotation_commands_and_reopens_for_stable_input() {
        let (send, receiver) = mpsc::channel(4);
        let mut gate = ControlGate {
            receiver,
            input_ready: Arc::new(StdMutex::new(false)),
            video_control_ready: Arc::new(AtomicBool::new(false)),
            video_negotiation_pending: Arc::new(AtomicBool::new(false)),
        };
        assert!(!gate.suspend_input());
        gate.enable_input();
        assert!(send.try_send(ControlCommand::Touch(TouchIntent::Tap { x: 1, y: 2 })).is_ok());
        assert!(gate.suspend_input());
        assert!(!*gate.input_ready.lock().unwrap());
        assert!(matches!(gate.receiver.try_recv(), Err(mpsc::error::TryRecvError::Empty)));
        assert!(!gate.suspend_input());
        gate.enable_input();
        assert!(*gate.input_ready.lock().unwrap());
        assert!(send.try_send(ControlCommand::Touch(TouchIntent::Tap { x: 3, y: 4 })).is_ok());
        assert!(matches!(gate.receiver.try_recv(), Ok(ControlCommand::Touch(TouchIntent::Tap { x: 3, y: 4 }))));
    }
}

impl Drop for ControlGate {
    fn drop(&mut self) {
        *self.input_ready.lock().unwrap() = false;
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
'''),
    ('''    pub(crate) fn input_ready(&self) -> Result<(), PublicFailure> {
        self.send(EventMessage::InputReady)
    }

''',
     '''    pub(crate) fn input_ready(&self) -> Result<(), PublicFailure> {
        self.send(EventMessage::InputReady)
    }

    pub(crate) fn input_suspended(&self) -> Result<(), PublicFailure> {
        self.send(EventMessage::InputSuspended)
    }

'''),
    ('''    emitter: EventEmitter,
    generation: DhGeneration,
    input_ready: Arc<AtomicBool>,
    lifecycle: Arc<AtomicU8>,
    media: MediaEmitter,
''',
     '''    emitter: EventEmitter,
    generation: DhGeneration,
    input_ready: Arc<StdMutex<bool>>,
    lifecycle: Arc<AtomicU8>,
    media: MediaEmitter,
'''),
    ('''        let (acknowledgements, acknowledgement_receiver) = mpsc::channel(ACK_QUEUE_CAPACITY);
        let (controls, control_receiver) = mpsc::channel(CONTROL_QUEUE_CAPACITY);
        let input_ready = Arc::new(AtomicBool::new(false));
        let video_control_ready = Arc::new(AtomicBool::new(false));
        let video_negotiation_pending = Arc::new(AtomicBool::new(false));
''',
     '''        let (acknowledgements, acknowledgement_receiver) = mpsc::channel(ACK_QUEUE_CAPACITY);
        let (controls, control_receiver) = mpsc::channel(CONTROL_QUEUE_CAPACITY);
        let input_ready = Arc::new(StdMutex::new(false));
        let video_control_ready = Arc::new(AtomicBool::new(false));
        let video_negotiation_pending = Arc::new(AtomicBool::new(false));
'''),
    ('''                        let _ = self.start.send(StartCommand::Shutdown);
                        let _ = self.cancel.send(true);
                        self.input_ready.store(false, Ordering::Release);
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
''',
     '''                        let _ = self.start.send(StartCommand::Shutdown);
                        let _ = self.cancel.send(true);
                        *self.input_ready.lock().unwrap() = false;
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
'''),
    ('''                        self.media.disable();
                        self.pending_request_id.store(0, Ordering::Release);
                        self.input_ready.store(false, Ordering::Release);
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
''',
     '''                        self.media.disable();
                        self.pending_request_id.store(0, Ordering::Release);
                        *self.input_ready.lock().unwrap() = false;
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
'''),
    ('''        intent: TouchIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::Touch(intent), "touch_input")
    }

''',
     '''        intent: TouchIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::Touch(intent), "touch_input")
    }

'''),
    ('''        intent: KeyboardIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::Keyboard(intent), "keyboard_input")
    }

''',
     '''        intent: KeyboardIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::Keyboard(intent), "keyboard_input")
    }

'''),
    ('''        intent: HardwareButtonIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(
            ControlCommand::HardwareButton(intent),
            "hardware_button_input",
''',
     '''        intent: HardwareButtonIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(
            generation,
            ControlCommand::HardwareButton(intent),
            "hardware_button_input",
'''),
    ('''        intent: RotationIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::Rotate(intent), "rotation")
    }

    pub(crate) fn release_all_input(&self, generation: DhGeneration) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::ReleaseAllInput, "input_cleanup")
    }

    fn require_input_ready(&self, generation: DhGeneration) -> Result<(), PublicFailure> {
        self.require_generation(generation, "input")?;
        self.require_ready_flag(
            &self.input_ready,
            "input",
            "Input requires authenticated HID services in the active generation.",
        )
    }

''',
     '''        intent: RotationIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::Rotate(intent), "rotation")
    }

    pub(crate) fn release_all_input(&self, generation: DhGeneration) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::ReleaseAllInput, "input_cleanup")
    }

    fn enqueue_input(
        &self,
        generation: DhGeneration,
        command: ControlCommand,
        stage: &'static str,
    ) -> Result<(), PublicFailure> {
        self.require_generation(generation, "input")?;
        let ready = self.input_ready.lock().unwrap();
        if self.lifecycle.load(Ordering::Acquire) != STATE_RUNNING || !*ready {
            return Err(invalid_control_state(
                stage,
                "Input requires authenticated HID services and trusted display geometry.",
            ));
        }
        self.enqueue_control(command, stage)
    }

'''),
    ('''        let previous = self.lifecycle.swap(STATE_STOPPED, Ordering::AcqRel);
        self.pending_request_id.store(0, Ordering::Release);
        self.input_ready.store(false, Ordering::Release);
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
''',
     '''        let previous = self.lifecycle.swap(STATE_STOPPED, Ordering::AcqRel);
        self.pending_request_id.store(0, Ordering::Release);
        *self.input_ready.lock().unwrap() = false;
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
'''),
    ('''        EventMessage::InputReady => (
            DhEventKind::InputReady,
            DhSessionState::Connected,
            DhConnectionPhase::Streaming,
''',
     '''        EventMessage::InputReady => (
            DhEventKind::InputReady,
            DhSessionState::Connected,
            DhConnectionPhase::Streaming,
            0,
            0,
            DhBytes::empty(),
            None,
        ),
        EventMessage::InputSuspended => (
            DhEventKind::InputSuspended,
            DhSessionState::Connected,
            DhConnectionPhase::Streaming,
'''),
])

change('Rust/DeviceHubFFI/src/protocol.rs', [
    ('''    )?;
    let mut screenshot_client = open_screenshot_service(readiness, provider, handshake).await?;
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,
''',
     '''    )?;
    let mut screenshot_client = open_screenshot_service(readiness, provider, handshake).await?;
    let (screenshot, dimensions) = read_screenshot(&mut screenshot_client, None).await?;
    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}

async fn read_screenshot(
    screenshot_client: &mut ScreenCaptureServiceClient<Box<dyn idevice::ReadWrite>>,
    display_id: Option<&str>,
) -> Result<(Vec<u8>, crate::png::PngDimensions), PublicFailure> {
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,
'''),
    ('''        )
    })?;
    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}

''',
     '''        )
    })?;
    Ok((screenshot, dimensions))
}

'''),
    ('screenshot_client.take_screenshot(None, ImageFormat::Png)',
     'screenshot_client.take_screenshot(display_id, ImageFormat::Png)'),
])

change('Sources/DeviceHubLive/DeviceHubNativeSessionClient.swift', [
    ('''                     .displayGeometry,
                     .inputReady,
                     .pairingCode,
                     .pairingListenerReady,
''',
     '''                     .displayGeometry,
                     .inputReady,
                     .inputSuspended,
                     .pairingCode,
                     .pairingListenerReady,
'''),
])

change('Sources/DeviceHubLive/DeviceHubNativeCallbackContext.swift', [
    ('''                lock.withLock {
                    currentGeometry = geometry
                }
            }
''',
     '''                lock.withLock {
                    currentGeometry = geometry
                }
            } else if case .inputSuspended = event {
                lock.withLock {
                    currentGeometry = nil
                }
            }
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/RemoteSessionOperation.swift', [
    ('''            }

        case let .displayGeometry(geometry):
            displayGeometry = geometry
''',
     '''            }

        case .inputSuspended:
            didEmitHIDReadiness = false
            displayGeometry = nil
            try emit(.hidReadinessChanged(.unavailable))

        case let .displayGeometry(geometry):
            displayGeometry = geometry
'''),
    ('''        case let .screenshot(screenshot):
            let image = try decode(screenshot)
            let orientation: ScreenOrientation =
                screenshot.pixelSize.height >= screenshot.pixelSize.width
                    ? .portrait
                    : .landscapeLeft
            let metadata = ScreenshotMetadata(
                generation: generation,
                receivedAt: now(),
                pixelSize: screenshot.pixelSize,
                orientation: orientation
            )
''',
     '''        case let .screenshot(screenshot):
            let image = try decode(screenshot)
            let orientation: ScreenOrientation
            let nativePixels: PixelSize
            if let displayGeometry {
                orientation = displayGeometry.orientation
                nativePixels = displayGeometry.pixelSize
                guard screenshot.pixelSize == orientation.orientedSize(for: nativePixels) else {
                    return
                }
            } else if screenshot.pixelSize.width > screenshot.pixelSize.height {
                // Standalone screenshots have no input geometry.
                orientation = .landscapeLeft
                nativePixels = PixelSize(width: screenshot.pixelSize.height, height: screenshot.pixelSize.width)
            } else {
                orientation = .portrait
                nativePixels = screenshot.pixelSize
            }
            let metadata = ScreenshotMetadata(
                generation: generation,
                receivedAt: now(),
                pixelSize: nativePixels,
                orientation: orientation
            )
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/NativeSessionLifecycle.swift', [
    ('''    /// The authenticated remote HID service is ready for ordered input.
    case inputReady
    case pairingCode(PairingCode)
    case pairingListenerReady(port: UInt16)
''',
     '''    /// The authenticated remote HID service is ready for ordered input.
    case inputReady
    /// PNG capture temporarily lost trusted touch geometry.
    case inputSuspended
    case pairingCode(PairingCode)
    case pairingListenerReady(port: UInt16)
'''),
    ('''        case .inputReady:
            "input-ready"
        case .pairingCode:
            "pairing-code"
''',
     '''        case .inputReady:
            "input-ready"
        case .inputSuspended:
            "input-suspended"
        case .pairingCode:
            "pairing-code"
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/PairingOperation.swift', [
    ('''             .displayGeometry,
             .inputReady,
             .rsdReady,
             .screenshot:
''',
     '''             .displayGeometry,
             .inputReady,
             .inputSuspended,
             .rsdReady,
             .screenshot:
'''),
])

change('Sources/DeviceHubLive/DeviceHubNativeEventDecoder.swift', [
    ('''        case DH_EVENT_INPUT_READY:
            return .event(.inputReady)

        case DH_EVENT_DISPLAY_GEOMETRY:
''',
     '''        case DH_EVENT_INPUT_READY:
            return .event(.inputReady)

        case DH_EVENT_INPUT_SUSPENDED:
            return .event(.inputSuspended)

        case DH_EVENT_DISPLAY_GEOMETRY:
'''),
])

# Treat the authenticated peer's display label separately from its identifiers.
# Rust char::is_control is Cc. Foundation's controlCharacters also includes
# Cf, which would reject emoji joiners and directional marks on both Swift paths.
change('Rust/DeviceHubFFI/src/model.rs', [
    ('display_name: peer.peer.name.clone(),',
     'display_name: peer_display_name(&peer.peer.name).to_owned(),'),
    ('fn require_owned_text(', '''fn peer_display_name(name: &str) -> &str {
    if require_owned_text(name, MAX_DISPLAY_NAME_BYTES, "Invalid display name.").is_ok() {
        name
    } else {
        "iPhone"
    }
}

fn require_owned_text('''),
])

display_check = '''        // Match Rust require_owned_text for display labels only.
        let scalars = value.unicodeScalars
        guard scalars.first?.properties.isWhitespace == false,
              scalars.last?.properties.isWhitespace == false,
              value.utf8.count <= maximumUTF8Length,
              !scalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw ERROR
        }'''
change(prefix + 'DeviceHubTransport/NativeSessionBoundary.swift', [
    ('''        try NativeSessionValidation.requireText(
            displayName,''',
     '''        try NativeSessionValidation.requireDisplayName(
            displayName,'''),
    ('enum NativeSessionValidation {', '''enum NativeSessionValidation {
    static func requireDisplayName(
        _ value: String,
        maximumUTF8Length: Int
    ) throws {
''' + display_check.replace('ERROR', 'NativeSessionContractError.invalidText') + '''
    }
'''),
])
change(prefix + 'DeviceHubPersistence/PairingIdentifiers.swift', [
    ('enum PairingTextValidation {', '''enum PairingTextValidation {
    private static func requireDisplayName(
        _ value: String,
        maximumUTF8Length: Int
    ) throws {
''' + display_check.replace('ERROR', 'PairingPersistenceError.invalidText(.displayName)') + '''
    }
'''),
    ('        let hasControlCharacters = value.unicodeScalars.contains {',
     '''        if field == .displayName {
            return try requireDisplayName(value, maximumUTF8Length: maximumUTF8Length)
        }
        let hasControlCharacters = value.unicodeScalars.contains {'''),
])

# The wire boundary and app share only finite categories, never native messages.
transport = prefix + 'DeviceHubTransport/'
change(transport + 'NativeSessionBoundary.swift', [
    ('        "pair_setup_failed",', '''        "pair_setup_failed",
        "pair_setup_auth",
        "pair_setup_closed",
        "pair_setup_peer",
        "pair_setup_response",
        "pair_setup_socket",
        "pair_setup_storage",
        "pair_setup_record",
        "pair_setup_provisionalBridge",
        "pair_setup_commitBridge",
        "pair_setup_saveDeadline",
        "pair_setup_timeout",'''),
    ('        "pair_setup",', '''        "pair_setup",
        "pair_setup_sent",
        "pair_setup_received",
        "pair_setup_identity",
        "pair_setup_saving",'''),
])
# One unreachable on-device address must not occupy the whole discovery
# window. Do not shorten authentication, pairing, control or screenshot I/O.
change('Rust/DeviceHubFFI/src/protocol.rs', [
    ('''    let stream = stage(
        CONNECT_TIMEOUT,
        PublicFailure::new(
            "remote_pairing_connect_failed",''',
     '''    let stream = stage(
        remote_connect_timeout(&operation.mode),
        PublicFailure::new(
            "remote_pairing_connect_failed",'''),
    ('fn should_promote_provisional_record(',
     '''fn remote_connect_timeout(mode: &RemoteMode) -> Duration {
    // Discovery normally has five seconds, including a fresh Bonjour retry.
    if matches!(mode, RemoteMode::PairVerify) {
        Duration::from_secs(2)
    } else {
        CONNECT_TIMEOUT
    }
}

fn should_promote_provisional_record('''),
    ('    fn pair_verify_discovery_completes_without_entering_the_tunnel_path() {',
     '''    fn only_candidate_tcp_connect_uses_the_short_discovery_budget() {
        assert_eq!(remote_connect_timeout(&RemoteMode::PairVerify), Duration::from_secs(2));
        for mode in [RemoteMode::ScreenshotProbe, RemoteMode::Screenshot, RemoteMode::ControlStream] {
            assert_eq!(remote_connect_timeout(&mode), CONNECT_TIMEOUT);
        }
    }

    #[test]
    fn pair_verify_discovery_completes_without_entering_the_tunnel_path() {'''),
])

# Diagnostic categories describe transport only. The native identity checks,
# authentication tags and all terminal protocol errors are kept intact.
change('Rust/DeviceHubFFI/src/protocol.rs', [
    ('''    match tokio::time::timeout(PAIR_VERIFY_TIMEOUT, client.attempt_pair_verify()).await {
        Ok(Ok(_)) => {}
        Ok(Err(error)) => return Err(pair_verify_failure(error)),''', '''    // Discovery can encounter a listening socket that never replies to
    // the initial handshake. Don't consume the entire reconnect window.
    let hello_timeout = match &operation.mode {
        RemoteMode::PairVerify => Duration::from_secs(2),
        _ => PAIR_VERIFY_TIMEOUT,
    };
    match tokio::time::timeout(hello_timeout, client.attempt_pair_verify()).await {
        Ok(Ok(_)) => {}
        Ok(Err(error)) => return Err(pair_hello_failure(error)),'''),
    ('''                "pair_verify_timeout",
                true,
                "The authenticated Pair Verify exchange timed out.",
            ));
        }
    }
    match tokio::time::timeout(''', '''                "pair_hello_timeout",
                true,
                "The initial handshake timed out.",
            ));
        }
    }
    match tokio::time::timeout('''),
    ('fn pair_verify_failure(error: IdeviceError) -> PublicFailure {', '''fn pair_hello_failure(error: IdeviceError) -> PublicFailure {
    let stage = match error {
        IdeviceError::Socket(error) => match error.kind() {
            std::io::ErrorKind::ConnectionReset => "pair_hello_reset",
            std::io::ErrorKind::UnexpectedEof | std::io::ErrorKind::BrokenPipe => "pair_hello_closed",
            std::io::ErrorKind::TimedOut => "pair_hello_timeout",
            _ => "pair_hello_transport",
        },
        IdeviceError::Timeout => "pair_hello_timeout",
        other => return pair_verify_failure(other),
    };
    PublicFailure::new("pair_verify_failed", stage, true, "The initial handshake was interrupted.")
}

fn pair_verify_failure(error: IdeviceError) -> PublicFailure {'''),
    ('    fn pair_verify_failures_preserve_secret_safe_protocol_checkpoints() {', '''    fn hello_errors_preserve_authentication_and_distinguish_transport() {
        use idevice::remote_pairing::errors::RemotePairingError;
        use std::io::ErrorKind;
        for (kind, expected) in [(ErrorKind::ConnectionReset, "pair_hello_reset"),
                                 (ErrorKind::UnexpectedEof, "pair_hello_closed"),
                                 (ErrorKind::BrokenPipe, "pair_hello_closed"),
                                 (ErrorKind::TimedOut, "pair_hello_timeout"),
                                 (ErrorKind::Other, "pair_hello_transport")] {
            let fail = pair_hello_failure(IdeviceError::Socket(kind.into()));
            assert!(fail.retryable);
            assert_eq!(fail.stage, expected);
        }
        let denied = pair_hello_failure(IdeviceError::RemotePairing(RemotePairingError::PairVerifyFailed));
        assert!(!denied.retryable);
        assert_eq!(denied.stage, "pair_verify_peer_rejection");
    }

    #[test]
    fn pair_verify_failures_preserve_secret_safe_protocol_checkpoints() {'''),
])
change(transport + 'NativeSessionBoundary.swift', [
    ('        "pair_verify_transport",', '''        "pair_verify_transport",
        "pair_hello_closed",
        "pair_hello_reset",
        "pair_hello_timeout",
        "pair_hello_transport",
        "device_trust_store",
        "device_trust_identity",
        "device_sync_failed",
        "device_trust_session",
        "device_developer_service",
        "device_developer_timeout",
        "device_sync_denied",
        "device_sync_refused",
        "device_sync_unreachable",
        "device_sync_timeout",
        "device_sync_changed",'''),
])

# In addition to ordinary Bonjour, request service names registered locally.
# The Foundation resolver and the original authenticated transport own all I/O
# to the peer. Never infer a hostname, port, address or pairing record.
change(transport + 'FoundationBonjour.swift', [
    ('import Darwin\nimport Foundation', '''import Darwin
import Foundation

#if canImport(dnssd)
import dnssd

// Look only in the local mDNSResponder registry. Some cellular-only paths
// have no multicast-capable LAN. A name is not an endpoint or an identity:
// NetService must still resolve the current TXT, port and numeric addresses.
private final class LocalPairingNames {
    private var names: Set<String> = []

    // The descriptor, callback context and Set stay on this worker. No callback
    // can escape DNSServiceProcessResult or race with reference deallocation.
    @concurrent static func read() async -> [String] {
        let state = LocalPairingNames()
        var ref: DNSServiceRef?
        let localOnly = UInt32.max  // kDNSServiceInterfaceIndexLocalOnly
        let code = DNSServiceBrowse(&ref, 0, localOnly, "_remotepairing._tcp", "local.",
            { _, flags, _, error, name, _, _, raw in
                guard error == 0, let name, let raw,
                      let value = String(validatingCString: name), UUID(uuidString: value) != nil else { return }
                let owner = Unmanaged<LocalPairingNames>.fromOpaque(raw).takeUnretainedValue()
                if flags & UInt32(kDNSServiceFlagsAdd) == 0 {
                    owner.names.remove(value)
                } else if owner.names.count < 16 {
                    owner.names.insert(value)
                }
            }, Unmanaged.passUnretained(state).toOpaque())
        guard code == 0, let ref else { return [] }
        defer { DNSServiceRefDeallocate(ref); withExtendedLifetime(state) {} }
        let fd = DNSServiceRefSockFD(ref)
        guard fd >= 0 else { return [] }
        var input = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let end = ContinuousClock.now.advanced(by: .milliseconds(460))
        for _ in 0..<24 {
            if Task.isCancelled || ContinuousClock.now >= end { break }
            let count = poll(&input, 1, 25)
            if count == 0 { continue }
            guard count > 0, input.revents & Int16(POLLIN) != 0,
                  DNSServiceProcessResult(ref) == 0 else { return [] }
        }
        return Task.isCancelled ? [] : state.names.sorted()
    }
}
#endif
'''),
    ('    private let bridge = FoundationBonjourBrowserDelegateBridge()',
     '''    private let bridge = FoundationBonjourBrowserDelegateBridge()
    private var localLookup: Task<Void, Never>?'''),
    ('        try bridge.start(handler: handler)', '''        try bridge.start(handler: handler)
        #if canImport(dnssd)
        localLookup?.cancel()
        localLookup = Task { @MainActor [weak self] in
            let names = await LocalPairingNames.read()
            guard !Task.isCancelled else { return }
            self?.bridge.resolveLocalNames(names)
        }
        #endif'''),
    ('''    func stop() {
        bridge.stop()
    }
}

/// Run-loop-confined delegate bridge for `NetServiceBrowser`''',
     '''    func stop() {
        localLookup?.cancel()
        localLookup = nil
        bridge.stop()
    }
}

/// Run-loop-confined delegate bridge for `NetServiceBrowser`'''),
    ('''        services[ObjectIdentifier(service)] = service
        service.delegate = self''',
     '''        resolve(service)
    }

    func resolveLocalNames(_ names: [String]) {
        guard browser != nil else { return }
        for name in names {
            guard !services.values.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                continue
            }
            resolve(NetService(domain: "local.", type: ValidatedRemotePairingService.serviceType, name: name))
        }
    }

    private func resolve(_ service: NetService) {
        services[ObjectIdentifier(service)] = service
        service.delegate = self'''),
    ('''        services.removeValue(forKey: ObjectIdentifier(service))
        service.delegate = nil
        service.stop()
        handler?(.removed(serviceName: service.name))''',
     '''        // Retire a supplementary resolver too. Its late result must not
        // resurrect an announcement withdrawn by the system browser.
        let removed = services.filter { $0.value.name.caseInsensitiveCompare(service.name) == .orderedSame }
        for (key, entry) in removed {
            services.removeValue(forKey: key)
            entry.delegate = nil
            entry.stop()
        }
        handler?(.removed(serviceName: service.name))'''),
])

# Retain the validated addresses from the same Bonjour record across the
# Swift boundary. The native wire request still contains exactly one endpoint.
change(transport + 'NativeSessionBoundary.swift', [
    ('    public let endpoint: NativeResolvedEndpoint\n    public let identifier: UUID',
     '''    public let endpoint: NativeResolvedEndpoint
    public internal(set) var resolvedEndpoints: [NativeResolvedEndpoint]
    public let identifier: UUID'''),
    ('        self.endpoint = endpoint\n        self.identifier = identifier',
     '''        self.endpoint = endpoint
        self.resolvedEndpoints = [endpoint]
        self.identifier = identifier'''),
])
change(transport + 'DeviceHubClientLive.swift', [
    ('''    return try NativeRemoteService(
        endpoint: endpoint,
        identifier: identifier,
        authTags: service.authTags
    )''',
     '''    var candidate = try NativeRemoteService(
        endpoint: endpoint,
        identifier: identifier,
        authTags: service.authTags
    )
    candidate.resolvedEndpoints = service.resolvedEndpoints
    return candidate'''),
])
change(transport + 'PairingOperation.swift', [
    ('import Foundation', 'import Foundation\nimport Security'),
    ('''    private func persist(
        requestID: NativePersistenceRequestID,
        operation: () async throws -> TargetPairingRecord
    ) async throws -> TargetPairingRecord {
        guard let nativeSession else {
            throw DeviceHubError.secureConnectionFailed
        }
        do {
            let record = try await operation()
            try await nativeSession.completePersistence(
                requestID,
                outcome: .succeeded
            )
            return record
        } catch let failure as NativeSessionFailure {
            throw mapNativeFailure(failure)
        } catch {
            do {
                try await nativeSession.completePersistence(
                    requestID,
                    outcome: .failed
                )
            } catch {
                throw DeviceHubError.secureConnectionFailed
            }
            throw DeviceHubError.corruptPairingRecord
        }
    }''',
     '''    private func persist(
        requestID: NativePersistenceRequestID,
        committing: Bool,
        operation: () async throws -> TargetPairingRecord
    ) async throws -> TargetPairingRecord {
        guard let nativeSession else {
            throw DeviceHubError.secureConnectionFailed
        }
        let record: TargetPairingRecord
        do {
            do {
                record = try await operation()
            } catch KeychainDriverError.osStatus(operation: .update, status: errSecNotAvailable) {
                // Retry one transient Keychain outage. The authenticated M5 upsert
                // and M6 promotion are idempotent. Never replay the native ack.
                try await Task.sleep(nanoseconds: 150_000_000)
                try Task.checkCancellation()
                record = try await operation()
            }
        } catch {
            // Preserve the write failure even if the native side has gone away.
            try? await nativeSession.completePersistence(requestID, outcome: .failed)
            throw PairSetupFailure.persistence(committing: committing, ack: false)
        }
        do {
            try await nativeSession.completePersistence(requestID, outcome: .succeeded)
        } catch {
            // The record exists. Never send a conflicting second acknowledgement.
            throw PairSetupFailure.persistence(committing: committing, ack: true)
        }
        return record
    }'''),
    ('''                operation: {
                    try await persistence.saveVerifiedM5''',
     '''                committing: false,
                operation: {
                    try await persistence.saveVerifiedM5'''),
    ('''                operation: {
                    try await persistence.commitM6''',
     '''                committing: true,
                operation: {
                    try await persistence.commitM6'''),
    ('/// Owns one explicitly initiated', '''public struct PairSetupFailure: Error {
    public enum Reason: String, Sendable {
        case auth, closed, peer, response, socket, storage, timeout, failed, incomplete
        case provisionalWrite, commitWrite, provisionalAck, commitAck
        case record, provisionalBridge, commitBridge, saveDeadline
    }
    public enum Stage: String, Sendable {
        case handshake = "pair_setup"
        case challengeSent = "pair_setup_sent"
        case responseReceived = "pair_setup_received"
        case awaitingIdentity = "pair_setup_identity"
        case saving = "pair_setup_saving"
        case stream
    }
    public let reason: Reason
    public let stage: Stage

    public var needsSaveRecovery: Bool {
        switch reason {
        case .storage, .provisionalWrite, .commitWrite, .provisionalAck, .commitAck,
             .provisionalBridge, .commitBridge, .saveDeadline: true
        default: false
        }
    }

    fileprivate static func persistence(committing: Bool, ack: Bool) -> Self {
        let reason: Reason = ack ? (committing ? .commitAck : .provisionalAck)
                                 : (committing ? .commitWrite : .provisionalWrite)
        return Self(reason: reason, stage: .saving)
    }

    static let incomplete = Self(reason: .incomplete, stage: .stream)

    private init(reason: Reason, stage: Stage) {
        self.reason = reason
        self.stage = stage
    }

    init?(_ failure: NativeSessionFailure) {
        let prefix = "pair_setup_"
        guard failure.code.hasPrefix(prefix),
              let reason = Reason(rawValue: String(failure.code.dropFirst(prefix.count))),
              !([Reason.provisionalWrite, .commitWrite, .provisionalAck, .commitAck].contains(reason)),
              let stage = Stage(rawValue: failure.stage) else { return nil }
        self.init(reason: reason, stage: stage)
    }
}

/// Owns one explicitly initiated'''),
    ('throw DeviceHubError.pairingRejected', 'throw PairSetupFailure.incomplete'),
    ('        } catch let error as DeviceHubError {\n            await record(error, stage: .pairing)',
     '''        } catch let detail as PairSetupFailure {
            await record(.pairingRejected, stage: .pairing)
            _ = await cleanup()
            continuation.finish(throwing: detail)
        } catch let error as DeviceHubError {
            await record(error, stage: .pairing)'''),
    ('            let error = mapNativeFailure(failure)\n            await record(error, stage: .pairing)',
     '''            if let detail = PairSetupFailure(failure) {
                await record(.pairingRejected, stage: .pairing)
                _ = await cleanup()
                continuation.finish(throwing: detail)
                return
            }
            let error = mapNativeFailure(failure)
            await record(error, stage: .pairing)'''),
    ('        case let .failed(failure):\n            throw mapNativeFailure(failure)',
     '''        case let .failed(failure):
            throw failure'''),
])

patch = ''.join(''.join(difflib.unified_diff(old.splitlines(keepends=True), new.splitlines(keepends=True),
    fromfile='a/' + path, tofile='b/' + path)) for path, (old, new) in changes.items())
destination = root / 'Patches/devicehub-media-diagnostics.patch'
destination.parent.mkdir(exist_ok=True)
destination.write_bytes(patch.encode())
manifest = json.loads((root / 'dependencies.json').read_text())
manifest['deviceHub']['probePatch'] = {
    'path': 'Patches/devicehub-media-diagnostics.patch',
    'sha256': hashlib.sha256(patch.encode()).hexdigest(),
    'files': {path: {'before': hashlib.sha256(old.encode()).hexdigest(),
                     'after': hashlib.sha256(new.encode()).hexdigest()}
              for path, (old, new) in changes.items()}
}
(root / 'dependencies.json').write_bytes((json.dumps(manifest, indent=2) + '\n').encode('utf-8'))
print('Generated probe patch for', len(changes), 'pinned source files')

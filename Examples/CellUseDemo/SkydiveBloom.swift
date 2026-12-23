// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import MetalKit
import SwiftUI
import simd

struct SkydiveBloom: View {
    let size: CGFloat
    let listening: Bool
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var fallback = false

    var body: some View {
        Group {
            if fallback {
                SkydiveEmblem(size:size)
            } else {
                GlassView(animated:visible && phase == .active && !reduceMotion,
                          listening:listening, fallback:$fallback)
                    .frame(width:size*1.2,height:size*1.2)
            }
        }
        .shadow(color:Color(red:0.09,green:0.29,blue:0.68).opacity(0.18),radius:15,y:12)
        .frame(width:size,height:size*1.2)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("Skydive")
        .accessibilityAddTraits(.isImage)
        .accessibilityIdentifier("skydive.orb")
        .allowsHitTesting(visible && !reduceMotion && !fallback)
    }
}

private struct GlassView: UIViewRepresentable {
    let animated: Bool
    let listening: Bool
    @Binding var fallback: Bool

    func makeCoordinator() -> Driver { Driver() }

    func makeUIView(context:Context) -> MTKView {
        let view = MTKView(frame:.zero,device:MTLCreateSystemDefaultDevice())
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColorMake(0,0,0,0)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.preferredFramesPerSecond = 30
        view.isPaused = true
        guard let device = view.device, let image = UIImage(named:"SkydiveHero")?.cgImage else {
            Task { @MainActor in fallback = true }
            return view
        }
        view.sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
        let driver = context.coordinator
        view.delegate = driver
        let pan = UIPanGestureRecognizer(target:driver,action:#selector(Driver.pan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        driver.setup = Task {
            do {
                let glass = try await SkydiveGlass.load(device:device,image:image,samples:view.sampleCount)
                guard !Task.isCancelled else { return }
                driver.glass = glass
                view.isPaused = !driver.animated
                view.draw()
            } catch {
                if !Task.isCancelled { fallback = true }
            }
        }
        return view
    }

    func updateUIView(_ view:MTKView,context:Context) {
        let driver = context.coordinator
        if !animated && driver.animated {
            driver.resetMotion()
            view.preferredFramesPerSecond = 30
        }
        driver.animated = animated
        driver.listening = listening
        view.isPaused = !animated || driver.glass == nil
        if view.isPaused && driver.glass != nil { view.setNeedsDisplay() }
    }

    static func dismantleUIView(_ view:MTKView, coordinator:Driver) {
        view.isPaused = true
        view.delegate = nil
        coordinator.setup?.cancel()
        coordinator.glass = nil
    }

    @MainActor final class Driver: NSObject, MTKViewDelegate {
        var animated = false
        var listening = false
        var glass: SkydiveGlass?
        var setup: Task<Void,Never>?
        private var last: CFTimeInterval?
        private var time: Float = 0
        private var strength: Float = 0
        private static let identity = simd_quatf(real:1,imag:.zero)
        private var orientation = Driver.identity
        private var spin = SIMD2<Float>.zero
        private var pull = SIMD2<Float>.zero
        private var previous = SIMD2<Float>.zero
        private var dragging = false
        private var released: Float?

        func resetMotion() {
            orientation = Self.identity
            spin = .zero
            pull = .zero
            dragging = false
            released = nil
            last = nil
        }

        // The mesh uses artwork coordinates, with positive Y pointing down.
        private func rotate(_ delta: SIMD2<Float>) {
            let angle = length(delta)
            guard angle > 0 else { return }
            let axis = SIMD3(-delta.y, delta.x, 0) / angle
            orientation = simd_normalize(simd_quatf(angle:angle,axis:axis) * orientation)
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard animated, let view = gesture.view as? MTKView, view.bounds.width > 0 else { return }
            let width = Float(view.bounds.width)
            let translation = gesture.translation(in:view)
            let travel = SIMD2(Float(translation.x),Float(translation.y)) / width
            if gesture.state == .began {
                view.preferredFramesPerSecond = 60
                released = nil
                dragging = true
                previous = .zero
                spin = .zero
            }
            guard dragging else { return }
            rotate((travel - previous) * .pi)
            previous = travel
            // Clip-space displacement tops out at 2% of the view width.
            pull = travel * (0.04 / (0.18 + length(travel)))
            if gesture.state == .ended {
                let v = gesture.velocity(in:view)
                let rate = SIMD2(Float(v.x),Float(v.y)) * (.pi / width)
                spin = rate * (24 / max(24,length(rate)))
            }
            if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                dragging = false
                released = 0
            }
        }

        private func advance(_ dt: Float, in view: MTKView) {
            guard let elapsed = released else { return }
            released = elapsed + dt
            if length(spin) > 0.65 {
                let decay = exp(-2.4 * dt)
                rotate(spin * ((1 - decay) / 2.4))
                spin *= decay
            } else if elapsed > 0.25 {
                orientation = simd_slerp(orientation,Self.identity,1 - exp(-4 * dt))
                if length(orientation.imag) < 0.001 {
                    orientation = Self.identity
                    pull = .zero
                    released = nil
                    view.preferredFramesPerSecond = 30
                }
            }
        }

        func mtkView(_ view:MTKView, drawableSizeWillChange size:CGSize) {
            if view.isPaused && glass != nil { view.draw() }
        }

        func draw(in view:MTKView) {
            guard let glass, let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable, let buffer = glass.queue.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor:pass) else { return }
            let now = CACurrentMediaTime()
            let dt = Float(min(0.05,now-(last ?? now)))
            last = now
            if animated {
                advance(dt,in:view)
                strength += ((listening ? 1 : 0) - strength)*dt*4
                time += dt*(1+strength*0.32)
            }
            let t = released ?? 0
            let spring = exp(-10 * t) * (cos(15 * t) + (10.0/15) * sin(15 * t))
            glass.draw(encoder,time:time,listening:strength,orientation:orientation,offset:pull * spring)
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

/// Keep the Metal view in its home layout throughout the descent.
struct SkydiveArrival: ViewModifier {
    let size: CGFloat
    let viewport: CGSize
    let insets: EdgeInsets
    let skip: Bool
    @Environment(\.scenePhase) private var phase
    @State private var start: Date?
    @State private var finished = false

    private let impact = 1.42
    private var duration: Double { impact + Landing.duration }

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: finished || start == nil)) { tick in
            let elapsed = start.map { tick.date.timeIntervalSince($0) } ?? 0
            let t = finished || skip ? duration : max(0, elapsed)
            let height = viewport.height + insets.top + insets.bottom
            let width = viewport.width + insets.leading + insets.trailing
            let launchSize = min(width * 0.72, height * 0.60)
            let top = insets.top
            // Center the whole lockup, including the 20pt gap and 50pt title in Launch.storyboard.
            let launchY = (height - 20 - 50) / 2
            let dive = smooth(t, 0.06, 1.04)
            let catchUp = smooth(t, 1.02, impact)
            let fade = smooth(t, 0.95, impact)
            let handoff = smooth(t, 0.16, 0.42)
            let scale = launchSize / size * (1 - dive) + 0.55 * dive + 0.45 * catchUp
            let landing = Landing(time: t - impact)
            let compression = landing.compression
            let diameter = size
            let approach = max(0, min(1, (t - impact + 0.4) / 0.4))
            let remaining = Landing.speed * 0.4 / 3 * (1 - approach * approach * approach)
            let contact = smooth(t, impact - 0.18, impact) * (1 - smooth(t, duration - 0.24, duration))
            content
                .opacity(min(1, handoff * 3))
                .overlay {
                    if handoff < 1 {
                        Image("LaunchBloom").resizable().frame(width:size, height:size)
                            .opacity(1 - handoff).accessibilityHidden(true)
                    }
                }
                // Preserve volume as the soft body flattens against the landing plane.
                .scaleEffect(x: scale / sqrt(1 - compression), y: scale * (1 - compression))
                .visualEffect { view, proxy in
                    let home = proxy.frame(in: .named("home")).midY + top
                    // Match Launch.storyboard, then descend toward the actual home position.
                    let descent = (launchY - home) * (1 - dive) - diameter * remaining * dive
                    // Move the center down by half the lost height to keep the base planted.
                    return view.offset(y: descent + diameter * (compression / 2 - landing.lift))
                }
                .background {
                    if contact > 0 {
                        Ellipse()
                            .fill(Color(red: 0.07, green: 0.23, blue: 0.48))
                            .frame(width: size * (0.66 + compression), height: size * 0.065)
                            .blur(radius: size * (0.04 + landing.lift * 0.22))
                            .opacity(contact * 0.21 / (1 + 9 * landing.lift))
                            .offset(y: size * 0.50)
                            .allowsHitTesting(false)
                    }
                    if fade < 1 {
                        GeometryReader { proxy in
                            let frame = proxy.frame(in: .named("home"))
                            let targetY = frame.midY + top - diameter * remaining
                            let focusY = launchY + (targetY - launchY) * dive
                            DiveSky(time: t, dive: dive, focusY: focusY)
                                .frame(width: width, height: height)
                                .overlay(alignment: .top) {
                                    if t < 0.41 {
                                        Text("Skydive")
                                            .font(.system(size: 42, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(height: 50)
                                            .offset(y: launchY + launchSize / 2 + 20)
                                            .opacity(1 - smooth(t, 0.07, 0.41))
                                    }
                                }
                                .position(x: width / 2 - insets.leading - frame.minX, y: height / 2 - top - frame.minY)
                                .opacity(1 - fade)
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                }
        }
        .task(id: phase) {
            guard !finished else { return }
            guard phase == .active else {
                if phase == .background || start != nil { finished = true }
                return
            }
            start = Date()
            try? await Task.sleep(for: .seconds(duration))
            finished = true
        }
        .onChange(of: skip, initial: true) { _, skip in
            if skip { finished = true }
        }
    }

    private func smooth(_ time: Double, _ start: Double, _ end: Double) -> Double {
        let u = min(1, max(0, (time - start) / (end - start)))
        return u * u * (3 - 2 * u)
    }

}

/// Distances are in icon diameters. Alternate a damped spring on contact
/// with free flight under constant gravity, losing energy on each landing.
private struct Landing {
    static let speed = 3.6
    private static let gravity = 8.8
    private static let restitution = 0.56
    private static let contactTime = 0.145
    private static let firstFlight = 2 * speed * restitution / gravity
    static let duration = 3 * contactTime + firstFlight * (1 + restitution)

    var lift = 0.0
    var compression = 0.0

    init(time: Double) {
        guard time >= 0, time < Self.duration else { return }
        var elapsed = time
        var velocity = Self.speed
        for bounce in 0...2 {
            if elapsed < Self.contactTime {
                let u = elapsed / Self.contactTime
                // The final contact dissipates the remaining energy without another takeoff.
                let spring = bounce == 2 ? u * (1 - u) * (1 - u)
                    : sin(.pi * u) * pow(Self.restitution, u) / .pi
                compression = 2 * velocity * Self.contactTime * spring
                return
            }
            elapsed -= Self.contactTime
            velocity *= Self.restitution
            let flight = 2 * velocity / Self.gravity
            if elapsed < flight {
                lift = elapsed * (velocity - Self.gravity * elapsed / 2)
                return
            }
            elapsed -= flight
        }
    }
}

private struct DiveSky: View {
    let time: Double
    let dive: Double
    let focusY: CGFloat

    var body: some View {
        Image("LaunchSky")
            .resizable().scaledToFill()
            .scaleEffect(1 + 2.8 * dive * dive, anchor: .bottom)
            .overlay {
                Canvas { context, size in
                    let origin = CGPoint(x: size.width / 2, y: focusY)
                    // Project short trails at progressively smaller depths toward the camera.
                    for i in 0..<136 {
                        let angle = Double(i) * 2.399963
                        let layer = Double(i % 7) / 6
                        let seed = sin(Double(i) * 72.359) * 43758.5453
                        let travel = time * time * (0.9 + layer) + abs(seed)
                        let z = 1 - travel.truncatingRemainder(dividingBy: 1)
                        let radius = size.width * (0.065 + 0.08 * layer)
                        func point(_ depth: Double) -> CGPoint {
                            let r = radius / max(0.02, depth)
                            return CGPoint(x: origin.x + cos(angle) * r, y: origin.y + sin(angle) * r * 1.6)
                        }
                        let head = point(z)
                        let tail = point(z + 0.32 * dive)
                        var path = Path()
                        path.move(to: tail)
                        path.addLine(to: head)
                        let light = Color.white.opacity(dive * (1 - z) * (0.45 + layer * 0.55))
                        context.stroke(path, with: .linearGradient(Gradient(colors: [.clear, light]),
                                       startPoint: tail, endPoint: head), lineWidth: 0.5 + layer * 1.5)
                    }
                }
                .blendMode(.plusLighter)
            }
            .clipped()
    }
}

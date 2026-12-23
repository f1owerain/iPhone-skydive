import CoreGraphics
import CoreVideo
import Foundation

// Pace only the outgoing stream. A pending action or a new sharing
// boundary always takes priority over idle throttling.
struct ScreenPacing {
    private var lastAttempt = Date.distantPast
    private var unchanged = 0

    mutating func shouldRender(_ stamp: Date, urgent: Bool) -> Bool {
        let interval = unchanged >= 3 ? 0.32 : 0.125
        guard stamp > lastAttempt, urgent || stamp.timeIntervalSince(lastAttempt) >= interval else { return false }
        lastAttempt = stamp
        return true
    }

    mutating func rendered(duplicate: Bool) {
        unchanged = duplicate ? min(3,unchanged+1) : 0
    }
}

// The worker writes a pooled buffer once. From then on the app only reads it.
struct PreparedScreen: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let duplicate: Bool
    var sample = ScreenSample()
    var switchChanged = false
}

actor SkydiveRenderer {
    private var pool: CVPixelBufferPool?
    private var previous: CVPixelBuffer?
    private var previousTime = Date.distantPast
    private let width: Int
    private let height: Int

    init(width:Int,height:Int) {
        self.width = width
        self.height = height
    }

    // Only use the early frame for a localized green switch transition.
    // Other taps, scrolling lists and unrelated animations use the normal gate.
    private func changedSwitch(at point: CGPoint, base: UnsafeRawPointer, stride: Int) -> Bool {
        guard point.x > 0.73, let previous, CVPixelBufferGetBytesPerRow(previous) == stride,
              CVPixelBufferLockBaseAddress(previous,.readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(previous,.readOnly) }
        guard let old = CVPixelBufferGetBaseAddress(previous) else { return false }
        let cx = Int(point.x * Double(width)), cy = Int(point.y * Double(height))
        var gained = 0, lost = 0, outside = 0, samples = 0
        for y in Swift.stride(from:height/12,to:height-height/12,by:max(1,width/160)) {
            for x in Swift.stride(from:0,to:width,by:max(1,width/160)) {
                let offset = y*stride + x*4
                let a = old.load(fromByteOffset:offset,as:UInt32.self)
                let b = base.load(fromByteOffset:offset,as:UInt32.self)
                if abs(x-cx) < width/8 && abs(y-cy) < width/18 {
                    func green(_ pixel: UInt32) -> Bool {
                        let g = Int((pixel >> 8) & 255)
                        return g > 120 && g > Int((pixel >> 16) & 255)+48 && g > Int(pixel & 255)+36
                    }
                    if green(a) && !green(b) { lost += 1 }
                    if !green(a) && green(b) { gained += 1 }
                    samples += 1
                } else if a != b {
                    outside += 1
                    if outside > 24 { return false }
                }
            }
        }
        return samples > 0 && abs(gained-lost)*10 > samples
    }

    func prepare(_ image:CGImage, time:Date, compareWith:Date?,
                 tapTarget: CGPoint? = nil, reference: Date? = nil) -> PreparedScreen? {
        guard !Task.isCancelled else { return nil }
        if pool == nil {
            let format: [CFString:Any] = [
                kCVPixelBufferIOSurfacePropertiesKey:[:] as CFDictionary,
                kCVPixelBufferWidthKey:width, kCVPixelBufferHeightKey:height,
                kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_32BGRA,
                kCVPixelBufferCGImageCompatibilityKey:true,
                kCVPixelBufferCGBitmapContextCompatibilityKey:true
            ]
            guard CVPixelBufferPoolCreate(nil,nil,format as CFDictionary,&pool) == kCVReturnSuccess else { return nil }
        }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil,pool,&output) == kCVReturnSuccess,
              let pixel = output, CVPixelBufferLockBaseAddress(pixel,[]) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel,[]) }
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        guard let base = CVPixelBufferGetBaseAddress(pixel),
              let context = CGContext(data:base,width:width,height:height,bitsPerComponent:8,bytesPerRow:stride,
                space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setBlendMode(.copy)
        context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
        context.flush()
        if compareWith == previousTime, let previous, CVPixelBufferGetBytesPerRow(previous) == stride,
           CVPixelBufferLockBaseAddress(previous,.readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(previous,.readOnly) }
            // Ignore clock / Dynamic Island animation only for duplicate
            // suppression. Every submitted frame still includes the full UI.
            let offset = (height / 20) * stride
            if let last = CVPixelBufferGetBaseAddress(previous),
               memcmp(base.advanced(by:offset),last.advanced(by:offset),stride*height-offset) == 0 {
                return PreparedScreen(buffer:pixel,duplicate:true)
            }
        }
        let changed = tapTarget.map { reference == previousTime && changedSwitch(at:$0,base:base,stride:stride) } ?? false
        previous = pixel
        previousTime = time
        return PreparedScreen(buffer:pixel,duplicate:false,sample:ScreenSample(base:base,width:width,height:height,stride:stride),switchChanged:changed)
    }
}

// Keep only a sparse in-memory reference to the view sent to the model.
// Exclude system status and home indicator animation from action confirmation.
struct ScreenSample: Sendable {
    private var pixels: [UInt32] = []
    init() {}
    init(base: UnsafeRawPointer, width: Int, height: Int, stride: Int) {
        pixels.reserveCapacity(160*256)
        for y in Swift.stride(from:height/12,to:height-height/16,by:max(1,height/240)) {
            for x in Swift.stride(from:width/32,to:width-width/32,by:max(1,width/160)) {
                pixels.append(base.load(fromByteOffset:y*stride+x*4,as:UInt32.self))
            }
        }
    }

    private static func differs(_ a: UInt32, _ b: UInt32) -> Bool {
        for shift in [0,8,16] {
            if abs(Int((a >> shift) & 255) - Int((b >> shift) & 255)) > 24 { return true }
        }
        return false
    }

    func changed(from other: Self) -> Int? {
        guard !pixels.isEmpty, pixels.count == other.pixels.count else { return nil }
        return pixels.indices.reduce(0) { $0 + (Self.differs(pixels[$1],other.pixels[$1]) ? 1 : 0) }
    }

    var count: Int { pixels.count }
    var hasContent: Bool {
        guard let first = pixels.first else { return false }
        return pixels.lazy.filter { Self.differs(first,$0) }.prefix(8).count == 8
    }
}

struct ScreenConfirmation {
    enum Kind { case tap, navigation, scroll, launch }
    let before: ScreenSample
    let kind: Kind
    private var candidate: ScreenSample?
    private var last = Date.distantPast

    private var unchangedFrames = 0

    // A single frame can still be the capture in flight at input time.
    // Two unchanged observations are a no-op, not a capture outage.
    var unchanged: Bool { unchangedFrames >= 2 }

    // iOS can keep delivering the previous app while Home or a launch
    // is pending. Those frames alone cannot rule out a delayed handoff.
    var needsRecovery: Bool { kind == .launch || !unchanged }

    mutating func captureInterrupted() {
        // Never compare across a gap. Require fresh evidence after recovery.
        candidate = nil
        unchangedFrames = 0
    }

    init(before: ScreenSample, kind: Kind) {
        self.before = before
        self.kind = kind
    }

    // Identical copies of the old screen, blank launch frames and a moving
    // transition cannot confirm an action. A timeout is handled as failure.
    mutating func accepts(_ sample: ScreenSample, at stamp: Date, switchChanged: Bool = false) -> Bool {
        guard stamp > last else { return false }
        last = stamp
        if kind == .tap && switchChanged { return true }
        // A small spinner can keep changing on an otherwise stationary list.
        // Require broader motion for scrolling without penalizing small taps.
        let minimum: Int
        switch kind {
        case .launch: minimum = max(8,sample.count/50)
        case .scroll: minimum = max(4,sample.count/400)
        case .tap, .navigation: minimum = 4
        }
        guard sample.hasContent, let changed = sample.changed(from:before) else {
            captureInterrupted()
            return false
        }
        unchangedFrames = changed < minimum ? unchangedFrames + 1 : 0
        guard changed >= minimum else {
            candidate = nil
            return false
        }
        defer { candidate = sample }
        guard let candidate, let motion = sample.changed(from:candidate) else { return false }
        return motion <= min(changed/4,sample.count/100)
    }
}

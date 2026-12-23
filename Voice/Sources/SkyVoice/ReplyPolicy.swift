/// Transient, session-local output policy. Don't narrate every display update.
public struct ReplyPolicy: Sendable {
    // Bound the interval in which speaker feedback suppression prevents voice input.
    public static func fitsPlayback(seconds: Double, suppressesMic: Bool) -> Bool {
        !suppressesMic || seconds <= 5
    }

    public static func shortCue(_ language: String) -> String {
        switch language {
        case "fr": "Réponse complète dans SkyPhone."
        case "es": "Respuesta completa en SkyPhone."
        case "hi": "पूरा जवाब SkyPhone में है।"
        default: "Full reply in SkyPhone."
        }
    }

    private var last: (text: String, time: Double)?
    public init() {}
    public mutating func next(_ input: String, now: Double) -> String? {
        let text = String(input.prefix(500))
        guard !text.isEmpty else { return nil }
        if let last, last.text == text, now - last.time < 5 { return nil }
        last = (text, now)
        return text
    }
}

import Foundation

/// Invalidate asynchronous route notifications on pause, stop or capture restart.
public struct VoiceRouteLifecycle: Sendable {
    public private(set) var session: UUID?
    public init() {}
    public mutating func start() -> UUID {
        let id = UUID()
        session = id
        return id
    }
    public mutating func end() { session = nil }
    public func accepts(_ id: UUID) -> Bool { session == id }
}

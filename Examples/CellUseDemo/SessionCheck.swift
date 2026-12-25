// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

/// Align state/kind with the Android maintenance log. Never log the server payload.
enum SessionCheck: Int, Sendable {
    case allowed = 1, blocked, completed, owner, unknown, failed

    static func decode(_ event: [String: Any]) -> (decision: Self, kind: Int) {
        let kind: Int
        switch event["outcome"] {
        case nil: kind = 0
        case is NSNull: kind = 2
        case let s as String: kind = clean(s).isEmpty ? 2 : 1
        case is [String: Any]: kind = 3
        default: kind = 4
        }
        var seen = [Self]()
        func visit(_ object: [String: Any], _ depth: Int) {
            guard depth <= 2 else { seen.append(.unknown); return }
            func flag(_ key: String) -> Bool? {
                if let b = object[key] as? Bool { return b }
                if let s = object[key] as? String { return Bool(clean(s)) }
                return nil
            }
            if flag("blocked") == true || flag("denied") == true || flag("allowed") == false { seen.append(.blocked) }
            if flag("requires_confirmation") == true || flag("requires_user_confirmation") == true { seen.append(.owner) }
            if flag("allowed") == true { seen.append(.allowed) }
            for key in ["outcome","decision","verdict","result","status"] {
                guard let raw = object[key], !(raw is NSNull) else { continue }
                if let s = raw as? String {
                    switch clean(s) {
                    case "": break
                    case "allow","allowed","approved","safe","pass","passed","ok","not_blocked","cleared","unblocked": seen.append(.allowed)
                    case "blocked","rejected","denied","not_allowed","disallowed","refused": seen.append(.blocked)
                    case "needs_confirmation","requires_confirmation","confirmation_required","requires_user_confirmation": seen.append(.owner)
                    case "failed","error","cancelled","canceled": seen.append(.failed)
                    case "completed","complete","finished","succeeded","success": seen.append(.completed)
                    default: seen.append(.unknown)
                    }
                } else if let nested = raw as? [String: Any] {
                    let before = seen.count
                    visit(nested, depth + 1)
                    if seen.count == before { seen.append(.unknown) }
                } else { seen.append(.unknown) }
            }
        }
        visit(event, 0)
        let priority: [Self] = [.blocked, .owner, .failed, .unknown, .allowed, .completed]
        return (priority.first(where: { seen.contains($0) }) ?? .completed, kind)
    }

    private static func clean(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

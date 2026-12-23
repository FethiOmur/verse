import Foundation

/// What kind of call a session is (`call_type` in its `call.json`; brain/verse_brain/runtime/call.py `LOADS` says what each may read).
/// It has no value for "not chosen yet": that is nil, and only a prepared session can be in it.
public enum CallType: String, Sendable, Codable, Equatable, CaseIterable {
    case interview, work
    case personal = "private"

    /// Verse shows cards by itself. In a private call only ⌥⌘↩ asks for one.
    public var hasAutomaticCards: Bool { self != .personal }

    /// The type a call runs with: an unprepared one without a type is work, a prepared one is never work by itself.
    public static func running(sessionDir: URL, mode: SessionMode) -> CallType? {
        CallFile.type(in: sessionDir) ?? (mode == .unprepared ? .work : nil)
    }
}

/// The `call.json` of a session folder. Its other keys (the brain's directives, the time cue) stay as they are.
public enum CallFile {
    public static let name = "call.json"

    /// The stored type; nil when there is none or it is not one this build knows.
    public static func type(in sessionDir: URL) -> CallType? {
        (object(in: sessionDir)?["call_type"] as? String).flatMap(CallType.init(rawValue:))
    }

    /// Stores the type. False when it could not: a file that is not a JSON object is his to correct and is left alone.
    @discardableResult
    public static func save(_ type: CallType, in sessionDir: URL) -> Bool { set("call_type", type.rawValue, in: sessionDir) }

    /// The session he picked under "Continues from"; "" when he picked none, nil when the name decides.
    public static func continuesFrom(in sessionDir: URL) -> String? { object(in: sessionDir)?["continues_from"] as? String }

    @discardableResult
    public static func saveContinuesFrom(_ session: String?, in sessionDir: URL) -> Bool { set("continues_from", session, in: sessionDir) }

    private static func set(_ key: String, _ value: String?, in sessionDir: URL) -> Bool {
        let url = sessionDir.appendingPathComponent(name)
        var o = object(in: sessionDir) ?? [:]
        if o.isEmpty, let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 4 { return false }
        o[key] = value
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return false }
        return (try? d.write(to: url, options: .atomic)) != nil
    }

    private static func object(in sessionDir: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: sessionDir.appendingPathComponent(name)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }
}

/// What the turn engine may match and show by itself in a call: the prepared questions and the facts.
struct CallMaterial: Sendable {
    var bank: Bank
    var facts: FactIndex
    /// Everything the session knows by name, for hearing: a name is spelled right whatever the call may show.
    var names: (bank: Bank, facts: FactIndex)

    /// `meFacts`: the numbers of his career profile. They are for interviews; a private call shows nothing by itself.
    static func load(sessionDir: URL, meFacts: URL?, type: CallType?) throws -> CallMaterial {
        let bank = try Bank.load(sessionDir: sessionDir)
        let all = try FactIndex.load(sessionDir: sessionDir, meFacts: meFacts)
        switch type {
        case .interview: return CallMaterial(bank: bank, facts: all, names: (bank, all))
        case .personal: return CallMaterial(bank: .empty, facts: .empty, names: (bank, all))
        case .work, nil: return CallMaterial(bank: bank, facts: try FactIndex.load(sessionDir: sessionDir), names: (bank, all))
        }
    }
}

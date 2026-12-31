import Foundation

/// A Kiro Crew: the one on this Mac, or another machine's that the one on this Mac is connected to.
struct CrewRef: Hashable {
    /// The id the local gateway knows it by; "" is the gateway on this Mac.
    var id: String
    var name: String

    static let local = CrewRef(id: "", name: "Kiro Crew")
    var isLocal: Bool { id.isEmpty }
    /// The machine, for a button that says where something will run.
    var place: String { isLocal ? "this Mac" : name }
}

/// One chat in a Kiro Crew.
struct CrewChat: Equatable {
    enum State { case waiting, running, idle }

    var crew: CrewRef
    /// What its crew calls it. Two crews can use the same key for different chats.
    var key: String
    /// The key a link to the chat needs, when that is known.
    var slot: String?
    var title: String
    var state: State
    /// The chat that opened this one, by key.
    var parent: String?
    var lastActive: Date?
    /// When the chat began, and when its last turn began or, at rest, ended, by another crew's
    /// clock. Only ever compared with that crew's other times.
    var created = 0.0
    var turned = 0.0
    var wait: CrewWait?
    /// How many of the chats it opened are busy.
    var helpers = 0

    var id: String { "crew:\(crew.id):\(key)" }
}

/// What a chat is waiting for.
enum CrewWait: Equatable {
    case approval(CrewApproval)
    case question(CrewQuestion)
    /// Something that can only be answered in Kiro Crew, and what to say about it. `id` is empty
    /// while it is not known which question or request it is.
    case elsewhere(String, id: String = "")

    /// Names this one wait, so that it is never mistaken for the next one in the same chat.
    var id: String {
        switch self {
        case .approval(let a): return a.target.id
        case .question(let q): return q.target.id
        case .elsewhere(_, let id): return id
        }
    }
}

/// A request to run something.
struct CrewApproval: Equatable {
    /// The one request an answer goes to.
    enum Target: Equatable {
        case local(id: String)
        case remote(slot: String, request: String, mid: String)

        var id: String {
            switch self {
            case .local(let id): return id
            case .remote(let slot, let request, let mid): return "\(slot)/\(request)/\(mid)"
            }
        }
    }

    var target: Target
    var tool: String
    /// Everything it would run with, as text.
    var command: String
    /// Why Allow is not offered here, or nil when it can be.
    var blocked: String?
}

/// A question with one answer to pick.
struct CrewQuestion: Equatable {
    enum Target: Equatable {
        case local(id: String, key: String)
        /// The dashboard's routes key an answer by the question's own text.
        case remote(ask: String, question: String)

        var id: String {
            switch self {
            case .local(let id, _): return id
            case .remote(let ask, _): return ask
            }
        }
    }
    struct Option: Equatable { var label: String; var hint: String }

    var target: Target
    var text: String
    var options: [Option]
    /// The most answers a bubble has room for.
    static let most = 5
}

/// What the person chose to do about a wait.
enum CrewChoice: Equatable {
    case allow, deny
    case option(String)
    /// Open the chat in Kiro Crew.
    case open
}

/// What became of an answer.
enum CrewOutcome: Equatable {
    case taken
    /// It had been settled before the answer came.
    case tooLate
    /// Kiro Crew did not take it.
    case refused
    /// It was not taken, and can't be from here: this one has to be answered in Kiro Crew.
    case notHere
    /// No answer came back, so it may or may not have been taken. Look again; never send it again.
    case unknown
}

/// Reading what a gateway sends. All of it is somebody else's text: nothing here trusts its shape.
enum CrewRead {
    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: #"\A(?:"# + pattern + #")\z"#, options: .regularExpression) != nil
    }
    /// What a link and a path may carry as a chat's key.
    static func isKey(_ s: String) -> Bool { matches(s, "[A-Za-z0-9][A-Za-z0-9._:-]{0,127}") }
    static func isCrewID(_ s: String) -> Bool { matches(s, "[a-z0-9][a-z0-9-]{0,62}") }
    /// An id the gateway made that goes into a path.
    static func isID(_ s: String) -> Bool { matches(s, "[A-Za-z0-9_-]{1,128}") }

    /// Seconds since 1970, or an ISO 8601 time.
    static func date(_ value: Any?) -> Date? {
        if let seconds = (value as? NSNumber)?.doubleValue { return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil }
        guard let text = value as? String else { return nil }
        let whole = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: whole)
    }

    /// The same as seconds since 1970, to the last digit given; 0 when it is no time.
    static func time(_ value: Any?) -> Double {
        guard let text = value as? String, let whole = date(text) else { return 0 }
        let part = text.range(of: #"\.\d+"#, options: .regularExpression).flatMap { Double("0" + text[$0]) } ?? 0
        return whole.timeIntervalSince1970 + part
    }

    static func title(_ value: Any?) -> String {
        let text = (value as? String ?? "").components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return text.isEmpty || text == "New Session…" ? "Untitled chat" : text
    }

    // MARK: Approvals

    /// What the agent says a call is for travels among its arguments. It is not run.
    private static let remarks: Set<String> = ["__toolUsePurpose", "__tool_use_purpose"]

    /// What a call would run, as a person reads it: the command first, then everything else. A
    /// tool that is not given a command is what there is to say first.
    static func command(_ input: String, tool: String) -> String {
        guard let data = input.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [tool, input].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        var lines: [String] = []
        let command = object["command"] as? String
        // Its name is above the words too, but only as much of it as there is room for.
        if command == nil || (tool.count > 20 && tool != command) { lines.append(tool) }
        if let command { lines.append(command) }
        for key in object.keys.sorted() {
            guard let value = object[key], !((key == "command" || remarks.contains(key)) && value is String) else { continue }
            let text = value as? String
                ?? (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\(value)"
            lines.append("\(key): \(text)")
        }
        return lines.joined(separator: "\n")
    }

    /// Whether a call is a command to run. Of any other tool there is only a name to go by, and that
    /// can be a title the agent wrote itself, so what a yes would do can't be told from here.
    static func isCommand(_ input: String?) -> Bool {
        guard let data = input?.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let command = object["command"] as? String else { return false }
        return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Whether a command is all there is to a call, but for how to run it. A tool that is not a
    /// shell can take a "command" too, such as "insert", and then the rest is what matters.
    static func isShell(_ input: String?) -> Bool {
        guard isCommand(input), let data = input?.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return Set(object.keys).subtracting(remarks)
            .isSubset(of: ["command", "description", "timeout", "cwd", "workdir", "working_dir", "working_directory"])
    }
    static let notACommand = "Only commands can be allowed here."

    /// Why a command can't be judged by looking at `text`, or nil when what is shown is all there is.
    static func blocked(_ text: String, cut: Bool) -> String? {
        if cut || text.contains("[truncated at ") { return "Kiro Crew sent only part of it." }
        if text.lowercased().contains("[redacted") { return "Part of it is hidden." }
        // Characters that draw nothing or turn text around can make a command read as another one.
        let sly = text.unicodeScalars.contains { c in
            if c == "\n" || c == "\t" || c == " " { return false }
            switch c.value {
            // Letters written from right to left change the order in which a line is read.
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
            case 0x2800, 0x1D159: return true       // drawn as nothing at all
            default: break
            }
            switch c.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .surrogate, .unassigned,
                 .nonspacingMark, .enclosingMark: return true       // drawn over the letter before
            default: return c.properties.isDefaultIgnorableCodePoint
            }
        }
        return sly || hasLookAlikes(text) ? "It has characters that can mislead." : nil
    }

    /// Whether `text` has a letter or sign that looks like another one where that can mislead: a
    /// word that mixes alphabets, as in "аpple" with a Cyrillic "а", or a sign that is drawn as
    /// a plain one but is not it. A word all in one alphabet is what it seems.
    private static func hasLookAlikes(_ text: String) -> Bool {
        var latin = false, other = false
        for c in text.unicodeScalars {
            switch c.value {
            case 0xFF01...0xFF60, 0xFFE0...0xFFEF, 0xFE50...0xFE6F: return true     // full-width and small forms
            case 0x037E, 0x1FEF, 0x212A: return true        // Greek question mark, Greek accent, kelvin: ; ` K
            case 0x2044, 0x2215, 0x2216, 0x29F5, 0x29F8, 0x29F9: return true        // slashes
            case 0x1D400...0x1D7FF, 0x1D00...0x1DBF: return true    // letters for formulas and for phonetics
            case 0x0370...0x052F, 0x1C80...0x1C8F, 0x1F00...0x1FFF, 0x2DE0...0x2DFF, 0xA640...0xA69F: other = true      // Greek and Cyrillic
            case 0..<0x02B0, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F:       // Latin, and signs
                if c.properties.isAlphabetic { latin = true }
                // A digit is part of a word; anything else ends it.
                else if !(0x30...0x39).contains(c.value) { (latin, other) = (false, false) }
            default: (latin, other) = (false, false)
            }
            if latin && other { return true }
        }
        return false
    }

    /// Marks on a card that change what a yes means: it overrides a security rule, covers more than
    /// this one call, or comes with a warning that belongs beside the button.
    static func hasMarks(_ card: [String: Any]) -> Bool {
        // Kiro Crew's own warning about a request comes in front of its title.
        if (card["tool"] as? String ?? "").lowercased().hasPrefix("warning") { return true }
        return card.contains { key, value in
            guard key.hasPrefix("deny_override") || ["aws_first_use", "soft_confirm", "session_allow"].contains(key) else { return false }
            if value is NSNull { return false }
            if let text = value as? String { return !text.isEmpty }
            if let number = value as? NSNumber { return number.boolValue }
            return true
        }
    }
    static let marked = "This one needs a closer look."

    // MARK: Questions

    /// A question that can be answered with one click, or what to say about one that can't.
    /// `target` makes the answer's address from the question's own id and text, and `id` names the
    /// card they are on.
    static func question(_ questions: [[String: Any]], id: String, target: (_ key: String, _ text: String) -> CrewQuestion.Target?) -> CrewWait {
        guard let q = questions.first, let text = q["question"] as? String, !text.isEmpty else { return .elsewhere("It has a question for you.", id: id) }
        guard questions.count == 1 else { return .elsewhere("It has \(questions.count) questions for you.", id: id) }
        let options = (q["options"] as? [[String: Any]] ?? []).map {
            CrewQuestion.Option(label: $0["label"] as? String ?? "", hint: $0["description"] as? String ?? "")
        }
        let many = q["multi_select"] as? Bool ?? q["multiSelect"] as? Bool ?? false
        // An answer is sent as the option's own words, so they have to be the words that were offered.
        let whole = !(options.map(\.label) + [text]).contains { $0.lowercased().contains("[redacted") }
        guard !many, whole, (1...CrewQuestion.most).contains(options.count), !options.contains(where: { $0.label.isEmpty }),
              Set(options.map(\.label)).count == options.count,
              let target = target(q["id"] as? String ?? "", text) else { return .elsewhere(text, id: id) }
        return .question(CrewQuestion(target: target, text: text, options: options))
    }

    /// Count each chat's busy children.
    static func countHelpers(_ chats: [CrewChat]) -> [CrewChat] {
        var busy: [String: Int] = [:]
        for chat in chats where chat.state == .running { if let parent = chat.parent { busy[parent, default: 0] += 1 } }
        return chats.map { var chat = $0; chat.helpers = busy[chat.key] ?? 0; return chat }
    }
}

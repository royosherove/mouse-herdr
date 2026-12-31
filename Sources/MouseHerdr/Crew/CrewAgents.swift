import AppKit

// How a Kiro Crew chat looks as one of the wheel's agents, and how one is opened.

extension AgentInfo {
    /// What is written largest: a Herdr agent's space, a chat's title.
    var headline: String { crew == nil ? space : sessionName }

    init(_ chat: CrewChat, finished: Bool = false) {
        let status: String
        switch chat.state {
        case .waiting: status = "blocked"
        case .running: status = "working"
        case .idle: status = finished ? "done" : "idle"
        }
        self.init(id: chat.id, agent: "Kiro Crew chat", status: status, space: chat.crew.name, tab: "")
        crew = chat
        title = chat.title
        lastActive = chat.lastActive
        helpers = chat.helpers
        guard chat.state == .waiting, let wait = chat.wait else { return }
        switch wait {
        case .approval(let approval):
            kind = "permission"
            let words = approval.command.isEmpty ? "It does not say what it would do." : approval.command
            message = Self.cut(words, command: true)
            let whole = message == words
            // Allow is offered only for what can be read here from its first letter to its last.
            if let why = approval.blocked ?? (whole ? nil : "It is too long to show whole.") {
                choices = [.deny, .open]
                prompt = "Allow isn't offered here. \(why)"
            } else {
                choices = [.allow, .deny, .open]
                prompt = "Runs on \(chat.crew.place) if you allow it"
            }
        case .question(let question):
            kind = "question"
            if Self.fits(question.text, command: false) {
                message = question.text
                choices = question.options.map { .option($0.label) }
                prompt = "Click an answer to send it"
                for (i, option) in question.options.enumerated() {
                    // A label too long for its button is shown in full when it is pointed at.
                    let hint = [option.label.count > 40 ? option.label : "", option.hint].filter { !$0.isEmpty }.joined(separator: "\n")
                    if !hint.isEmpty { hints[i + 1] = String(hint.prefix(400)) }
                }
            } else {
                elsewhere(question.text)
            }
        case .elsewhere(let text, _): elsewhere(text)
        }
        screenOptions = choices.map { choice in
            switch choice {
            case .allow: return "Allow once on \(chat.crew.place)"
            case .deny: return "Deny"
            case .open: return "Open in Kiro Crew"
            case .option(let label): return label
            }
        }
    }

    private mutating func elsewhere(_ text: String) {
        message = Self.cut(text, command: false)
        choices = [.open]
        prompt = "This one is answered in Kiro Crew"
    }

    /// True when a bubble has room for all of `text`.
    static func fits(_ text: String, command: Bool) -> Bool {
        text.count <= 1600 && RingModel.textHeight(text, command: command) <= roomForWords(NSScreen.screens.map(\.visibleFrame.height))
    }

    /// How tall the words of a bubble may be, so that it fits on the lowest of these screens with
    /// the most buttons it can have.
    static func roomForWords(_ screens: [CGFloat]) -> CGFloat {
        let most = CGFloat(CrewQuestion.most)
        let rest = 3 * RingModel.pad + RingModel.headerHeight + 6 + 22 + 12 + most * RingModel.optionHeight + (most - 1) * RingModel.optionGap
            + RingModel.hintHeight + 20
        return min(280, max(40, (screens.min() ?? 900) - rest))
    }

    /// `text`, or as much of its start as a bubble has room for.
    private static func cut(_ text: String, command: Bool) -> String {
        if fits(text, command: command) { return text }
        var length = 400
        while length > 1, !fits(String(text.prefix(length)), command: command) { length /= 2 }
        return String(text.prefix(length)) + "…"
    }

    /// A chat that has been quiet for longer than this is left out, unless it is pinned.
    static let chatQuiet: TimeInterval = 24 * 3600
    /// The most chats at rest that are shown for one crew.
    static let mostQuietChats = 12

    /// The chats worth a wedge: all that wait and all that work, and of the others the ones that
    /// were busy lately. A chat that another chat opened shows up only while it waits, as a
    /// Herdr sub-agent does; until then its opener counts it.
    static func chats(_ chats: [CrewChat], finished: Set<String>, pinned: Set<String>, now: Date = Date()) -> [AgentInfo] {
        var resting: [String: Int] = [:]
        return chats.sorted { ($0.lastActive ?? .distantPast) > ($1.lastActive ?? .distantPast) }.filter { chat in
            if chat.state == .waiting { return true }
            if chat.parent != nil { return false }
            if chat.state == .running || pinned.contains(chat.id) { return true }
            guard let last = chat.lastActive, now.timeIntervalSince(last) < chatQuiet else { return false }
            resting[chat.crew.id, default: 0] += 1
            return resting[chat.crew.id]! <= mostQuietChats
        }.map { AgentInfo($0, finished: finished.contains($0.id)) }
    }
}

extension CrewWatcher {
    /// Bring a chat up in the Kiro Crew app or, without that app, in the browser.
    func open(_ chat: CrewChat) {
        Log.write("kiro crew: opening \(chat.id)")
        links(to: chat) { app, page in
            if let app, NSWorkspace.shared.urlForApplication(toOpen: app) != nil {
                NSWorkspace.shared.open(app)
            } else if let page {
                NSWorkspace.shared.open(page)
            }
        }
    }
}

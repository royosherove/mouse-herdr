import Foundation

/// A crew on another machine, as the gateway on this Mac sees it.
struct RemoteCrew: Equatable, Identifiable {
    enum State: Equatable {
        /// It is connected, and has not been heard from yet.
        case looking
        case connected(chats: Int)
        /// The gateway on this Mac has no connection to it. MouseHerdr never makes one.
        case notConnected
        /// It is connected, but did not say what its chats are. They are what they last were.
        case notAnswering
    }

    var crew: CrewRef
    var state: State
    var id: String { crew.id }
}

/// The chats of the crews on other machines that the gateway on this Mac is connected to.
///
/// These are the dashboard's own routes and not a promised API, so all of it is kept here, apart
/// from the local chats: when it fails, they stay. A crew is only ever reached through the local
/// gateway, and only while that is already connected to it.
final class CrewRemotes {
    private let gateway: CrewGateway
    init(_ gateway: CrewGateway) { self.gateway = gateway }

    private let lock = NSLock()
    private var answersPass = true
    /// False once the local gateway has said that it does not pass answers to questions on, as
    /// Kiro Crew 0.17 does not. Such questions are then left to Kiro Crew.
    private(set) var passesAnswers: Bool {
        get { lock.lock(); defer { lock.unlock() }; return answersPass }
        set { lock.lock(); answersPass = newValue; lock.unlock() }
    }
    func reset() { passesAnswers = true }

    /// The crews there are, without their chats; nil when the gateway did not say.
    func crews() -> [RemoteCrew]? {
        ((gateway.send("GET", "/api/instances").json as? [String: Any])?["instances"] as? [[String: Any]]).map(Self.crews)
    }

    static func crews(_ rows: [[String: Any]]) -> [RemoteCrew] {
        let found = rows.compactMap { row -> RemoteCrew? in
            guard let id = row["id"] as? String, CrewRead.isCrewID(id), row["disabled"] as? Bool != true else { return nil }
            let name = String(CrewRead.title(row["name"] ?? id).prefix(40))
            let connected = (row["status"] as? [String: Any])?["state"] as? String == "connected"
            return RemoteCrew(crew: CrewRef(id: id, name: name), state: connected ? .looking : .notConnected)
        }
        // The name is what tells a person where something will run, so no two may look the same.
        let names = Dictionary(found.map { ($0.crew.name.lowercased(), 1) }, uniquingKeysWith: +)
        return found.map { crew in
            var crew = crew
            let name = crew.crew.name.lowercased()
            if names[name] != 1 || [CrewRef.local.name.lowercased(), CrewRef.local.place.lowercased()].contains(name) {
                crew.crew.name += " (\(crew.id))"
            }
            return crew
        }
    }

    private func path(_ crew: CrewRef, _ rest: String) -> String { "/api/instances/\(crew.id)/\(rest)" }

    /// The chats of a crew that is connected; nil when it did not say.
    func chats(of crew: CrewRef) -> [CrewChat]? {
        guard let rows = gateway.send("GET", path(crew, "chat-slots")).json as? [[String: Any]] else { return nil }
        var chats = rows.compactMap { Self.chat($0, crew: crew) }
        // What a waiting chat asks is not in that list, so it is looked up when there is one.
        if rows.contains(where: { $0["pending_approval"] as? Bool == true }) {
            let full = gateway.send("GET", path(crew, "proxy/api/chat/slots")).json as? [[String: Any]] ?? []
            for row in full {
                guard let i = chats.firstIndex(where: { $0.key == row["key"] as? String }), chats[i].state == .waiting,
                      let card = row["pending_approval_info"] as? [String: Any],
                      let approval = Self.approval(card, slot: chats[i].key) else { continue }
                chats[i].wait = .approval(approval)
            }
        }
        if rows.contains(where: { $0["needs_input"] as? Bool == true }) {
            for i in chats.indices where passesAnswers {
                guard rows.contains(where: { $0["key"] as? String == chats[i].key && $0["needs_input"] as? Bool == true }),
                      case .elsewhere? = chats[i].wait else { continue }
                let asked = (gateway.send("GET", path(crew, "proxy/api/chat/slots/\(chats[i].key)/question")).json as? [String: Any])?["pending"] as? [[String: Any]]
                if let first = asked?.first, let wait = Self.question(first, slot: chats[i].key) { chats[i].wait = wait }
            }
        }
        return CrewRead.countHelpers(chats)
    }

    /// How a turn ended, and when it did and had begun, by its crew's clock.
    struct TurnEnd: Equatable {
        var at: Double
        var well: Bool
        /// When that was too many messages ago, the time of the oldest one there is.
        var began: Double
    }

    /// The last turn of a chat that has ended, from the chat's last messages; the list does not
    /// say. `heard` is false when they were not to be had.
    func lastEnd(of chat: CrewChat) -> (heard: Bool, end: TurnEnd?) {
        let slot = gateway.send("GET", path(chat.crew, "proxy/api/chat/slots/\(chat.key)?limit=10")).json as? [String: Any]
        guard let messages = slot?["messages"] as? [[String: Any]] else { return (false, nil) }
        return (true, Self.lastEnd(messages, running: slot?["running"] as? Bool == true))
    }

    /// What Kiro Crew writes in a chat by itself, as if the chat had said it.
    private static let notices: Set<String> = ["compaction", "session_reload", "session_switch", "memory_change", "taskrunner_notice"]
    private static func isReply(_ row: [String: Any]) -> Bool {
        let meta = row["meta"] as? [String: Any] ?? [:]
        if let kind = meta["kind"] as? String, notices.contains(kind) { return false }
        // The list of the files that a turn changed comes without words, after a turn that failed too.
        return !(meta["file_changes"] != nil && (row["content"] as? String ?? "").isEmpty)
    }

    /// `running` says that the turn the last messages belong to is still going on.
    static func lastEnd(_ messages: [[String: Any]], running: Bool) -> TurnEnd? {
        var going = running, replied: Double?, cut: Double?
        func end(_ began: Double) -> TurnEnd? {
            (cut ?? replied).map { TurnEnd(at: $0, well: cut == nil, began: began) }
        }
        for row in messages.reversed() {
            let role = row["role"] as? String ?? "", at = CrewRead.time(row["ts"])
            if ["user", "nudge", "inject", "subagent"].contains(role) {     // where a turn began
                if let end = end(at) { return end }
                going = false
            } else if going {
                continue
            } else if let meta = row["meta"] as? [String: Any], meta["kind"] as? String == "stop_event" {
                // A stop that was declined has a mark too, but stopped nothing.
                if (meta["state"] as? String)?.hasPrefix("stop_declined") != true { cut = cut ?? at }
            } else if role == "error", replied == nil {
                cut = cut ?? at
            } else if role == "assistant", isReply(row) {
                // This can come after the stop: what was said before it.
                replied = replied ?? at
            }
        }
        return end(CrewRead.time(messages.first?["ts"]))
    }

    static func chat(_ row: [String: Any], crew: CrewRef) -> CrewChat? {
        guard let key = row["key"] as? String, CrewRead.isKey(key) else { return nil }
        var chat = CrewChat(crew: crew, key: key, slot: key, title: CrewRead.title(row["title"]), state: .idle)
        // The chat that opened it, or a worker's root. One that the owner only placed under another
        // in the list ("nest") is a chat of its own.
        let parent = row["parent"] as? [String: Any]
        chat.parent = (parent?["via"] as? String == "nest" ? nil : parent?["key"] as? String) ?? row["crew_root"] as? String
        chat.lastActive = CrewRead.date(row["last_turn_ts"]) ?? CrewRead.date(row["last_ts"])
        chat.created = CrewRead.time(row["created"])
        chat.turned = CrewRead.time(row["last_turn_ts"])
        if row["pending_approval"] as? Bool == true {
            chat.state = .waiting
            chat.wait = .elsewhere("It is asking for an approval.")
        } else if row["needs_input"] as? Bool == true {
            chat.state = .waiting
            chat.wait = .elsewhere("It has a question for you. Answer it in Kiro Crew.")
        } else if row["running"] as? Bool == true {
            chat.state = .running
        }
        return chat
    }

    /// Only a chat's own request: a background job's is answered on a route that older gateways
    /// don't pass on.
    static func approval(_ card: [String: Any], slot: String) -> CrewApproval? {
        guard card["origin"] as? String == "native", let request = card["request_id"] as? String, !request.isEmpty,
              let mid = card["request_mid"] as? String, !mid.isEmpty else { return nil }
        let input = card["tool_input"] as? String, tool = card["tool"] as? String ?? ""
        let command = CrewRead.command(input ?? "", tool: tool)
        let blocked = CrewRead.isCommand(input) && card["tool_kind"] as? String == "execute"
            ? CrewRead.blocked(command, cut: false) ?? (CrewRead.hasMarks(card) ? CrewRead.marked : nil) : CrewRead.notACommand
        return CrewApproval(target: .remote(slot: slot, request: request, mid: mid), tool: tool,
                            command: command, blocked: blocked)
    }

    static func question(_ row: [String: Any], slot: String) -> CrewWait? {
        guard row["slot"] as? String == slot, let ask = row["ask_id"] as? String, CrewRead.isID(ask),
              let questions = row["questions"] as? [[String: Any]] else { return nil }
        return CrewRead.question(questions, id: ask) { _, text in .remote(ask: ask, question: text) }
    }

    // MARK: Answering

    /// Send an answer to one crew, once, and say what became of it. Never on the main thread.
    func answer(_ slot: String, request: String, mid: String, allow: Bool, on crew: CrewRef) -> CrewOutcome {
        guard CrewRead.isCrewID(crew.id), CrewRead.isKey(slot) else { return .refused }
        // Naming the request and its message binds the answer to the card that was shown. The two
        // actions settle that one request and nothing after it.
        let reply = gateway.send("POST", path(crew, "proxy/api/chat/slots/\(slot)/approve"),
                                 body: ["action": allow ? "approved" : "rejected_once", "origin": "native",
                                        "request_id": request, "request_mid": mid], timeout: 15)
        return Self.outcome(reply)
    }

    func answer(_ ask: String, question: String, with label: String, on crew: CrewRef) -> CrewOutcome {
        guard CrewRead.isCrewID(crew.id), CrewRead.isID(ask) else { return .refused }
        let reply = gateway.send("POST", path(crew, "proxy/api/ask-question/\(ask)/answer"), body: ["answers": [question: label]], timeout: 15)
        if case .refused(_, "proxy_path_denied") = reply { passesAnswers = false; return .notHere }
        return Self.outcome(reply)
    }

    static func outcome(_ reply: CrewGateway.Reply) -> CrewOutcome {
        // These two say that there was no connection to send it over.
        if case .refused(503, let code) = reply, ["proxy_peer_not_connected", "proxy_no_credential"].contains(code) { return .refused }
        return CrewLocal.outcome(reply) { $0["ok"] as? Bool == true }
    }
}

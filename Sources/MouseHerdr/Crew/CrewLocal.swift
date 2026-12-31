import Foundation

/// The chats of the Kiro Crew on this Mac, read and answered through its Crew API (`/v1`).
/// Used from one queue at a time, except for `answer` and `slot`, which keep nothing.
final class CrewLocal {
    private let gateway: CrewGateway
    init(_ gateway: CrewGateway) { self.gateway = gateway }

    enum Look: Equatable {
        case chats([CrewChat], finished: Set<String>)
        case notRunning
        /// It is there, but gave no answer or an error.
        case notAnswering
        /// It is running, but would not hand over a login.
        case noLogin
        /// It answers, but not on the routes this needs.
        case tooOld
    }

    /// The last chat list. It is used again for as long as the gateway says it has not changed.
    private var list: (etag: String?, rows: [[String: Any]])?
    /// Where the last look at the events got to. Nil before the first one.
    private var seen: Int?
    /// False once the gateway has said that it can't list questions, as Kiro Crew 0.17 can't.
    private var listsQuestions = true
    private var questions: [[String: Any]] = []
    private var questionsRead = Date.distantPast
    /// The chats that a finished turn has been heard of, until they are seen at rest.
    private var ended: Set<String> = []
    /// The requests that belong to no listed chat, as last read.
    private var jobs: [CrewChat] = []
    /// Which chat a dashboard key stands for.
    private var chatForSlot: [String: String] = [:]

    /// The gateway lets an agent ask a question while no dashboard is open only if somebody has
    /// read the questions in the last 60 seconds, so they are read at least this often.
    private static let questionAge: TimeInterval = 20

    /// Start afresh, as if the gateway had never been looked at.
    func reset() {
        list = nil
        seen = nil
        listsQuestions = true
        questions = []
        questionsRead = .distantPast
        chatForSlot = [:]
        ended = []
        jobs = []
    }

    func look() -> Look {
        // The gateway can tell of the end of a turn a moment before the chat's own row does, and the
        // row may not be had at all this time. So an end is kept until the chat is seen at rest.
        _ = noteTurnsEnded()
        let rows: [[String: Any]]
        switch gateway.send("GET", "/v1/crew/chats", etag: list?.etag) {
        case .ok(_, let http) where http.statusCode == 304:
            rows = list?.rows ?? []
        case let reply where reply.json != nil:
            guard case .ok(_, let http) = reply, let found = (reply.json as? [String: Any])?["data"] as? [[String: Any]] else { return .tooOld }
            rows = found
            list = (http.value(forHTTPHeaderField: "ETag"), found)
        case .refused(404, _): return .tooOld
        case .noLogin: return .noLogin
        case .refused(401, _), .refused(403, _): return .noLogin
        case .unreachable: return .notRunning
        default: return .notAnswering
        }
        var chats = rows.compactMap { Self.chat($0) }
        addApprovals(to: &chats)
        addQuestions(to: &chats)
        let working = Set(chats.filter { $0.state == .running }.map(\.key))
        var finished = ended.subtracting(working)
        // A later turn may have been stopped since the events were read, or they could not be read.
        // Without them now, the ends are kept for the next look.
        if !finished.isEmpty { finished = noteTurnsEnded() ? finished.intersection(ended) : [] }
        ended.subtract(finished)
        return .chats(CrewRead.countHelpers(chats), finished: finished)
    }

    static func chat(_ row: [String: Any], now: Date = Date()) -> CrewChat? {
        guard let id = row["id"] as? String, CrewRead.isID(id) else { return nil }
        let status = row["status"] as? String ?? ""
        var chat = CrewChat(crew: .local, key: id, title: CrewRead.title(row["title"]), state: .idle)
        chat.parent = row["parent_id"] as? String
        switch status {
        case "needs_approval":
            chat.state = .waiting
            chat.wait = .elsewhere("It is asking for an approval.")
        case "needs_input":
            chat.state = .waiting
            chat.wait = .elsewhere("It has a question for you. Answer it in Kiro Crew.")
        // Older gateways say this of a chat for good, however long ago it was that it ended so.
        case "needs_choice" where CrewRead.date(row["last_activity_at"]).map { now.timeIntervalSince($0) < 86400 } ?? true:
            chat.state = .waiting
            chat.wait = .elsewhere("It offers choices. Pick one in Kiro Crew.", id: "choices")
        case "running": chat.state = .running
        default: break
        }
        chat.lastActive = CrewRead.date(chat.state == .running ? row["last_turn_at"] : row["last_activity_at"])
        return chat
    }

    // MARK: Approvals

    private func addApprovals(to chats: inout [CrewChat]) {
        // Asked for every time and not only when a chat says so: a background job has no chat.
        guard let found = (gateway.send("GET", "/v1/crew/owner/approvals?limit=100").json as? [String: Any])?["data"] as? [[String: Any]] else {
            // Not heard of is not gone. They stay, but nothing can be answered from what is old.
            chats += jobs.map { var job = $0; job.wait = .elsewhere("It is asking for an approval."); return job }
            return
        }
        jobs = []
        guard !found.isEmpty else { return }
        // The dashboard's own row for a chat carries the marks that change what a yes means.
        var cards: [String: [[String: Any]]] = [:]
        if found.contains(where: { $0["conversation"] is String }) {
            for row in gateway.send("GET", "/api/chat/slots").json as? [[String: Any]] ?? [] {
                guard let slot = row["key"] as? String, let first = row["pending_approval_info"] as? [String: Any] else { continue }
                cards[slot] = [first] + (first["more"] as? [[String: Any]] ?? [])
            }
        }
        for row in found {       // oldest first
            let slot = row["conversation"] as? String
            guard let approval = Self.approval(row, cards: slot.flatMap { cards[$0] }) else { continue }
            let key = (row["crew"] as? [String: Any])?["chat"] as? String ?? slot.flatMap { chat(for: $0, among: chats) }
            if let i = chats.firstIndex(where: { $0.key == key }) {
                if case .approval? = chats[i].wait { continue }     // one at a time, in order
                chats[i].state = .waiting
                chats[i].wait = .approval(approval)
                chats[i].slot = slot
            } else {
                // Asked by a background job, or by a chat that the list leaves out.
                var chat = CrewChat(crew: .local, key: approval.target.id, slot: slot,
                                    title: slot == nil ? "Background job" : "Another chat", state: .waiting)
                chat.lastActive = CrewRead.date(row["created_at"])
                chat.wait = .approval(approval)
                chats.append(chat)
                jobs.append(chat)
            }
        }
    }

    /// `cards` is what the dashboard shows for the same chat; nil when that could not be read.
    static func approval(_ row: [String: Any], cards: [[String: Any]]?) -> CrewApproval? {
        guard let id = row["id"] as? String, CrewRead.isID(id), row["state"] as? String == "pending" else { return nil }
        let arguments = row["arguments"] as? [String: Any]
        let input = arguments?["input"] as? String, tool = row["tool"] as? String ?? ""
        let command = CrewRead.command(input ?? "", tool: tool)
        var blocked = CrewRead.isCommand(input) ? nil : CrewRead.notACommand
        blocked = blocked ?? CrewRead.blocked(command, cut: arguments?["truncated"] as? Bool != false)
        if blocked == nil, !isPlain(row, input: input, cards: cards) { blocked = CrewRead.marked }
        return CrewApproval(target: .local(id: id), tool: tool, command: command, blocked: blocked)
    }

    /// Whether a yes would mean this one call and no more. Without a card that says so, it may not.
    private static func isPlain(_ row: [String: Any], input: String?, cards: [[String: Any]]?) -> Bool {
        if let job = row["background_request"] as? [String: Any] {
            // An app's request for lasting access and the start of a task are asked in the same way.
            let id = job["id"] as? String ?? ""
            return CrewRead.isShell(input) && !CrewRead.hasMarks(job) && !id.hasPrefix("host-exec-grant") && (job["run_task_id"] ?? NSNull()) is NSNull
                && !CrewRead.hasMarks(["tool": row["tool"] ?? ""])
        }
        // Every card of the chat that shows the same words, because nothing says which is this one.
        let same = (cards ?? []).filter { $0["origin"] as? String == "native" && $0["tool_input"] as? String == input }
        return !same.isEmpty && same.allSatisfy { $0["tool_kind"] as? String == "execute" && !CrewRead.hasMarks($0) }
    }

    /// The listed chat behind a dashboard key. Newer gateways say it with the approval itself.
    private func chat(for slot: String, among chats: [CrewChat]) -> String? {
        if let known = chatForSlot[slot], chats.contains(where: { $0.key == known }) { return known }
        let found = chatID(of: slot)
        chatForSlot[slot] = found
        return found
    }

    private func chatID(of slot: String) -> String? {
        guard CrewRead.isKey(slot) else { return nil }
        return (gateway.send("GET", "/api/chat/slots/\(slot)?crew_chat_id=1&limit=1").json as? [String: Any])?["crew_chat_id"] as? String
    }

    // MARK: Questions

    private func addQuestions(to chats: inout [CrewChat]) {
        guard listsQuestions else { return nameQuestions(in: &chats) }
        let asked = list?.rows.contains { $0["status"] as? String == "needs_input" } == true
        if asked || Date().timeIntervalSince(questionsRead) >= Self.questionAge {
            switch gateway.send("GET", "/v1/crew/owner/questions?limit=100") {
            case .refused(404, _):
                listsQuestions = false
                return nameQuestions(in: &chats)
            case let reply:
                questions = (reply.json as? [String: Any])?["data"] as? [[String: Any]] ?? []
                questionsRead = Date()
            }
        }
        for row in questions {
            guard let i = chats.firstIndex(where: { $0.key == row["chat"] as? String }) else { continue }
            if case .elsewhere? = chats[i].wait, let wait = Self.question(row) { chats[i].wait = wait }
        }
    }

    /// Where questions can't be listed there is nothing more to learn of one, so it has its name now.
    private func nameQuestions(in chats: inout [CrewChat]) {
        let asking = Set((list?.rows ?? []).filter { $0["status"] as? String == "needs_input" }.compactMap { $0["id"] as? String })
        for i in chats.indices where asking.contains(chats[i].key) {
            if case .elsewhere(let text, _)? = chats[i].wait { chats[i].wait = .elsewhere(text, id: "question") }
        }
    }

    static func question(_ row: [String: Any]) -> CrewWait? {
        guard let id = row["id"] as? String, CrewRead.isID(id), row["state"] as? String == "pending" else { return nil }
        switch row["kind"] as? String {
        case "choice":
            return CrewRead.question(row["questions"] as? [[String: Any]] ?? [], id: id) { key, _ in key.isEmpty ? nil : .local(id: id, key: key) }
        case "form": return .elsewhere("It has a form for you to fill in.", id: id)
        case "link": return .elsewhere("It wants you to open a page.", id: id)
        default: return .elsewhere("It has a question for you.", id: id)
        }
    }

    // MARK: Turns that ended

    /// Keep in `ended` the chats whose latest turn to end has ended well. False when the gateway
    /// did not say.
    private func noteTurnsEnded() -> Bool {
        guard let since = seen else {
            // The first look only finds out where the events are now.
            seen = (gateway.send("GET", "/v1/crew/events?limit=0").json as? [String: Any])?["latest_seq"] as? Int
            return seen != nil
        }
        switch gateway.send("GET", "/v1/crew/events?since=\(since)&limit=1000") {
        case .refused(410, _):       // too long ago, or the gateway has started over
            seen = nil
            ended = []      // how later turns ended can't be told any more
            return false
        case let reply:
            guard let events = (reply.json as? [String: Any])?["events"] as? [[String: Any]] else { return false }
            seen = events.compactMap { $0["seq"] as? Int }.max() ?? since
            for event in events where event["type"] as? String == "chat.turn.completed" {       // oldest first
                guard let data = event["data"] as? [String: Any], let chat = data["chat"] as? String else { continue }
                // One that was stopped or failed also takes back the end of the turn before it.
                if data["result"] as? String == "completed" { ended.insert(chat) } else { ended.remove(chat) }
            }
            return true
        }
    }

    // MARK: Answering

    /// Send an answer, once, and say what became of it. Never call this on the main thread.
    func answer(_ approval: String, allow: Bool) -> CrewOutcome {
        guard CrewRead.isID(approval) else { return .refused }
        let reply = gateway.send("POST", "/v1/crew/owner/approvals/\(approval)/decision",
                                 body: ["decision": allow ? "allow" : "deny"], timeout: 15)
        return Self.outcome(reply) { $0["state"] as? String == (allow ? "allowed" : "denied") }
    }

    func answer(_ question: String, key: String, with label: String) -> CrewOutcome {
        guard CrewRead.isID(question) else { return .refused }
        let reply = gateway.send("POST", "/v1/crew/owner/questions/\(question)/answer",
                                 body: ["action": "accept", "answers": [key: label]], timeout: 15)
        return Self.outcome(reply) { $0["state"] as? String == "answered" }
    }

    static func outcome(_ reply: CrewGateway.Reply, taken: ([String: Any]) -> Bool) -> CrewOutcome {
        switch reply {
        case .ok:
            guard let object = reply.json as? [String: Any] else { return .unknown }
            return taken(object) ? .taken : .unknown
        case .refused(404, _), .refused(409, _), .refused(410, _): return .tooLate
        case .refused(let status, _): return status >= 500 ? .unknown : .refused
        case .unreachable, .busy, .noLogin: return .refused
        case .unknown: return .unknown
        }
    }

    /// The dashboard's key for a chat, which its link needs. The Crew API does not give it, so the
    /// dashboard's chats are asked in turn, those with the same title first.
    func slot(for chat: CrewChat) -> String? {
        let rows = gateway.send("GET", "/api/chat/slots").json as? [[String: Any]] ?? []
        let same = rows.filter { CrewRead.title($0["title"]) == chat.title }
        let others = rows.filter { CrewRead.title($0["title"]) != chat.title }
        let end = Date().addingTimeInterval(10)
        for row in same + others {
            guard Date() < end else { return nil }
            if let slot = row["key"] as? String, chatID(of: slot) == chat.key { return slot }
        }
        return nil
    }
}

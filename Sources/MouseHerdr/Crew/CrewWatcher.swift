import Foundation

/// How things stand with the Kiro Crew on this Mac. It is optional, as Herdr is, and it is left
/// alone until the person turns it on.
enum CrewStatus: Equatable {
    case off
    /// Turned on, and not looked at yet.
    case looking
    case notInstalled
    case notRunning
    /// It is there, but gave no answer or an error. The chats are what they last were.
    case notAnswering
    /// It is running, but gave no login.
    case noLogin
    /// It does not have the routes this needs.
    case tooOld
    case running(chats: Int)

    /// A short description for the window and the log.
    var summary: String {
        switch self {
        case .off: return "off"
        case .looking: return "checking…"
        case .notInstalled: return "not installed"
        case .notRunning: return "not running"
        case .notAnswering: return "not answering"
        case .noLogin: return "gave no login"
        case .tooOld: return "too old"
        case .running(let n): return n == 0 ? "running, no chats" : "running, \(n) chat\(n == 1 ? "" : "s")"
        }
    }

    var isRunning: Bool { if case .running = self { return true }; return false }
}

/// Keeps track of the chats of every Kiro Crew this Mac can see, and sends answers to them.
///
/// Everything here is used on the main thread; the work is done on queues of its own. This Mac's
/// crew and the others are looked at apart from each other, so neither waits for the other or
/// goes away with it.
final class CrewWatcher {
    private(set) var status = CrewStatus.off
    private(set) var remotes: [RemoteCrew] = []
    /// Every chat last seen, this Mac's first.
    var chats: [CrewChat] { local + remotes.flatMap { remote[$0.id] ?? [] } }
    private var local: [CrewChat] = []
    private var remote: [String: [CrewChat]] = [:]
    /// When the look that last told of each crew was begun, by crew id.
    private(set) var asked: [String: Date] = [:]
    /// The chats that ended a turn and have done nothing since, by id.
    private(set) var finished: Set<String> = []

    /// Something above has changed or been confirmed.
    var onChange: (() -> Void)?
    /// A chat started waiting on the person, or finished.
    var onNews: ((_ waiting: Bool, _ finished: Bool) -> Void)?

    private let gateway: CrewGateway
    private let here: CrewLocal
    private let elsewhere: CrewRemotes
    private let hereQueue = DispatchQueue(label: "mm.crew", qos: .userInitiated)
    /// The other crews are looked at side by side, so that one that hangs holds up no other.
    private let elsewhereQueue = DispatchQueue(label: "mm.crew.remotes", qos: .userInitiated, attributes: .concurrent)
    private let actions = DispatchQueue(label: "mm.crew.actions", qos: .userInitiated, attributes: .concurrent)
    /// Goes up when Kiro Crew is turned on or off, so that whatever was under way then is ignored.
    private var round = 0
    private var hereBusy = false, hereAgain = false
    private var elsewhereBusy = false, elsewhereAgain = false
    private var crewsBusy: Set<String> = [], crewsAgain: Set<String> = []
    private var elsewhereLooked = Date.distantPast
    private var before: [String: Before] = [:]
    private var metCrews: Set<String> = []
    /// Up to when, by its crew's clock, the turns of each chat of another crew are old news.
    private var old: [String: Double] = [:]
    /// The newest time each other crew has told of.
    private var newest: [String: Double] = [:]
    /// The chats that are being asked how their last turn ended.
    private var reading: Set<String> = []

    /// How often the other crews are looked at while nobody is looking at the wheel or the window.
    static let remotePause: TimeInterval = 10
    /// A crew that was last heard from longer ago than this has come back.
    static let longAgo: TimeInterval = 60

    init(gateway: CrewGateway = CrewGateway()) {
        self.gateway = gateway
        here = CrewLocal(gateway)
        elsewhere = CrewRemotes(gateway)
    }

    /// Turn Kiro Crew on or off. Off means that no login is held or asked for and nothing is read.
    func turn(on: Bool) {
        round += 1
        gateway.allow(on)
        status = on ? .looking : .off
        remotes = []
        local = []
        remote = [:]
        asked = [:]
        finished = []
        before = [:]
        metCrews = []
        old = [:]
        newest = [:]
        reading = []
        hereBusy = false
        hereAgain = false
        elsewhereBusy = false
        elsewhereAgain = false
        crewsBusy = []
        crewsAgain = []
        elsewhereLooked = .distantPast
        hereQueue.async { [here] in here.reset() }
        elsewhere.reset()
        onChange?()
        if on { look(closely: true) }
    }

    /// Look at every crew again. `closely` is for when the person is looking: a look that is
    /// already under way began before this was asked, so another follows it.
    func look(closely: Bool) {
        guard status != .off else { return }
        lookHere(closely)
        if closely || Date().timeIntervalSince(elsewhereLooked) >= Self.remotePause { lookElsewhere(closely) }
    }

    private func lookHere(_ closely: Bool) {
        guard !hereBusy else { hereAgain = hereAgain || closely; return }
        hereBusy = true
        let round = round
        hereQueue.async { [weak self, here] in
            let start = Date()
            let found: CrewLocal.Look? = CrewGateway.tool() == nil ? nil : here.look()
            DispatchQueue.main.async {
                guard let self, self.round == round else { return }
                self.hereBusy = false
                self.took(found, asked: start)
                if self.hereAgain { self.hereAgain = false; self.lookHere(false) }
            }
        }
    }

    private func took(_ found: CrewLocal.Look?, asked start: Date) {
        let was = status
        var ended: Set<String> = []
        switch found {
        case .chats(let chats, let turns)?:
            local = chats
            status = .running(chats: chats.count)
            asked[CrewRef.local.id] = start
            ended = Set(chats.filter { turns.contains($0.key) }.map(\.id))
        case .notRunning?: status = .notRunning
        case .notAnswering?: status = .notAnswering
        case .noLogin?: status = .noLogin
        case .tooOld?: status = .tooOld
        case nil: status = .notInstalled
        }
        if !status.isRunning, status != .notAnswering { local = [] }
        if isGone { (remotes, remote) = ([], [:]) }
        if status.summary != was.summary, !(status.isRunning && was.isRunning) { Log.write("kiro crew: \(status.summary)") }
        if status.isRunning { note(local, of: [CrewRef.local.id], ended: ended) }
        onChange?()
    }

    /// There is no gateway to ask about the other crews, or no way to ask it.
    private var isGone: Bool { [.notInstalled, .notRunning, .noLogin].contains(status) }

    private func lookElsewhere(_ closely: Bool) {
        guard !elsewhereBusy else { elsewhereAgain = elsewhereAgain || closely; return }
        // The other crews are reached through this Mac's; without it there is nobody to ask.
        elsewhereBusy = true
        elsewhereLooked = Date()
        let round = round
        elsewhereQueue.async { [weak self, elsewhere] in
            let found = CrewGateway.tool() == nil ? nil : elsewhere.crews()
            DispatchQueue.main.async {
                guard let self, self.round == round else { return }
                self.elsewhereBusy = false
                let was = Dictionary(self.remotes.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
                // One read that failed does not mean that there are no crews.
                self.remotes = (found ?? (self.isGone ? [] : self.remotes)).map { crew in
                    // What a connected crew last said stands until it says something else.
                    guard crew.state == .looking, let state = was[crew.id], state != .notConnected else { return crew }
                    return RemoteCrew(crew: crew.crew, state: state)
                }
                let connected = self.remotes.filter { $0.state != .notConnected }
                self.remote = self.remote.filter { id, _ in connected.contains { $0.id == id } }
                self.asked = self.asked.filter { id, _ in id == CrewRef.local.id || connected.contains { $0.id == id } }
                for crew in connected { self.look(at: crew.crew, closely) }
                self.onChange?()
                if self.elsewhereAgain { self.elsewhereAgain = false; self.lookElsewhere(true) }
            }
        }
    }

    private func look(at crew: CrewRef, _ closely: Bool) {
        guard !crewsBusy.contains(crew.id) else {
            if closely { crewsAgain.insert(crew.id) }
            return
        }
        crewsBusy.insert(crew.id)
        let round = round
        elsewhereQueue.async { [weak self, elsewhere] in
            let start = Date()
            let found = elsewhere.chats(of: crew)
            DispatchQueue.main.async {
                guard let self, self.round == round else { return }
                self.crewsBusy.remove(crew.id)
                let again = self.crewsAgain.remove(crew.id) != nil
                // It may have been disconnected meanwhile.
                guard let i = self.remotes.firstIndex(where: { $0.id == crew.id && $0.state != .notConnected }) else { return }
                self.remotes[i].state = found.map { .connected(chats: $0.count) } ?? .notAnswering
                if let found {
                    self.remote[crew.id] = found
                    let fresh = self.asked[crew.id].map { start.timeIntervalSince($0) < Self.longAgo } ?? false
                    self.asked[crew.id] = start
                    self.note(found, of: [crew.id], ended: [])
                    self.noteTurns(found, of: crew, fresh: fresh)
                }
                self.onChange?()
                if again { self.look(at: self.remotes[i].crew, false) }
            }
        }
    }

    /// Other crews don't tell of the end of a turn. But the list says when each chat's last turn
    /// ended, so one that ended between two looks is noticed too, however short it was. `fresh` is
    /// false when the crew has not been heard from for a while: what ended meanwhile is old.
    private func noteTurns(_ chats: [CrewChat], of crew: CrewRef, fresh: Bool) {
        let before = newest[crew.id] ?? 0
        for chat in chats {
            let last = max(chat.turned, chat.created)
            newest[crew.id] = max(newest[crew.id] ?? 0, last)
            // A chat not met before counts from the last look on if it is newer than all there was then.
            let since = old[chat.id] ?? (before == 0 || chat.created <= before ? last : before)
            // A chat that another opened gives no news, and none later of what it ended until then.
            old[chat.id] = fresh && chat.parent == nil ? since : last
            if fresh, chat.state == .idle, chat.parent == nil, last > since { askHowItEnded(chat, since: since) }
        }
    }

    /// Give the news of a turn that ended well after `since`. Nothing waits for the reply; without
    /// one, the next look asks again.
    private func askHowItEnded(_ chat: CrewChat, since: Double) {
        guard reading.insert(chat.id).inserted else { return }
        let round = round
        elsewhereQueue.async { [weak self, elsewhere] in
            let (heard, end) = elsewhere.lastEnd(of: chat)
            DispatchQueue.main.async {
                guard let self, self.round == round else { return }
                self.reading.remove(chat.id)
                // What is told of once is old from then on, and so is what came before a gap.
                guard heard, self.old[chat.id] == since else { return }
                self.old[chat.id] = max(chat.turned, end?.at ?? 0, since)
                // Words that Kiro Crew added after a turn that is old, such as "/agent" gives, are no news.
                guard let end, end.well, end.at > since, end.began.map({ $0 >= since }) ?? true else { return }
                if self.before[chat.id]?.state == .idle { self.finished.insert(chat.id) }
                self.onChange?()
                self.onNews?(false, true)
            }
        }
    }

    // MARK: News

    /// What was last known of a chat, for telling what is new about it.
    struct Before: Equatable {
        var state: CrewChat.State
        var wait: String
    }

    /// What is new about a chat: it has started waiting, or it has finished. `ended` says whether
    /// a turn of it has ended well.
    static func news(_ chat: CrewChat, before: Before?, ended: Bool) -> (waiting: Bool, finished: Bool) {
        if chat.state == .waiting {
            guard let before, before.state == .waiting else { return (true, false) }
            // Still waiting, but for something else than it was.
            let now = chat.wait?.id ?? ""
            return (!now.isEmpty && !before.wait.isEmpty && now != before.wait, false)
        }
        guard chat.state == .idle, chat.parent == nil else { return (false, false) }
        return (false, ended)
    }

    /// Compare what the crews that answered said with what they said before. A crew that did not
    /// answer keeps its past, so that coming back is not news.
    private func note(_ chats: [CrewChat], of crews: Set<String>, ended: Set<String>) {
        var waiting = false, done = false
        for chat in chats where crews.contains(chat.crew.id) {
            // The first look at a crew only learns how things stand.
            if metCrews.contains(chat.crew.id) {
                let new = Self.news(chat, before: before[chat.id], ended: ended.contains(chat.id))
                waiting = waiting || new.waiting
                done = done || new.finished
                if new.finished { finished.insert(chat.id) }
            }
            if chat.state != .idle { finished.remove(chat.id) }
        }
        before = before.filter { id, _ in !crews.contains { id.hasPrefix("crew:\($0):") } }
        for chat in chats { before[chat.id] = Before(state: chat.state, wait: chat.wait?.id ?? "") }
        metCrews.formUnion(crews)
        if waiting || done { onNews?(waiting, done) }
    }

    // MARK: Answering

    /// The waits with an answer on its way, and which of their buttons it is. The next wait of the
    /// same chat can be here before the reply is, and is not the one being answered.
    private(set) var answering: [String: Int] = [:]
    /// The button of an answer on its way to what this chat was shown to be waiting for.
    func onItsWay(_ chat: CrewChat) -> Int? { answering[key(chat)] }
    /// The waits whose answer got no reply, and when that was given up on. Until a look that was
    /// begun later has told of the crew, none of them is sent another answer.
    private var unsure: [String: Date] = [:]
    private func key(_ chat: CrewChat) -> String { "\(chat.id) \(chat.wait?.id ?? "")" }

    /// Send an answer to what the chat was shown to be waiting for. It is sent once: when no word
    /// comes back it is not known whether it was taken, and only another look can tell.
    func answer(_ chat: CrewChat, _ choice: CrewChoice, button: Int, then done: @escaping (CrewOutcome) -> Void) {
        let key = key(chat)
        guard status != .off, let wait = chat.wait, answering[key] == nil else { done(.refused); return }
        if let since = unsure[key] {
            guard let look = asked[chat.crew.id], look > since else { done(.unknown); self.look(closely: true); return }
            unsure[key] = nil
        }
        let send: () -> CrewOutcome
        switch (wait, choice) {
        case (.approval(let approval), .allow), (.approval(let approval), .deny):
            let allow = choice == .allow
            guard !allow || approval.blocked == nil else { done(.refused); return }
            switch approval.target {
            case .local(let id): send = { [here] in here.answer(id, allow: allow) }
            case .remote(let slot, let request, let mid):
                send = { [elsewhere] in elsewhere.answer(slot, request: request, mid: mid, allow: allow, on: chat.crew) }
            }
        case (.question(let question), .option(let label)) where question.options.contains { $0.label == label }:
            switch question.target {
            case .local(let id, let key): send = { [here] in here.answer(id, key: key, with: label) }
            case .remote(let ask, let text): send = { [elsewhere] in elsewhere.answer(ask, question: text, with: label, on: chat.crew) }
            }
        default: done(.refused); return
        }
        answering[key] = button
        // What was asked and answered stays out of the log.
        Log.write("kiro crew: answering \(chat.id)")
        actions.async { [weak self] in
            let outcome = send()
            DispatchQueue.main.async {
                Log.write("kiro crew: the answer to \(chat.id): \(outcome)")
                self?.answering[key] = nil
                if outcome == .unknown { self?.unsure[key] = Date() }
                done(outcome)
                self?.look(closely: true)
            }
        }
    }

    // MARK: Opening

    /// Find out what opens a chat: the desktop app's link, and the dashboard's own page for when
    /// there is no desktop app. Neither carries a login.
    func links(to chat: CrewChat, _ done: @escaping (_ app: URL?, _ page: URL?) -> Void) {
        finished.remove(chat.id)
        actions.async { [gateway, here] in
            let slot = chat.slot ?? (chat.crew.isLocal && chat.key.hasPrefix("chat_") ? here.slot(for: chat) : nil)
            let port = gateway.port ?? CrewGateway.defaultPort
            let links = Self.links(slot: slot, crew: chat.crew, port: port)
            DispatchQueue.main.async { done(links.app, links.page) }
        }
    }

    static func links(slot: String?, crew: CrewRef, port: Int) -> (app: URL?, page: URL?) {
        // A key that a link can't carry opens Kiro Crew without picking a chat.
        guard let slot, CrewRead.isKey(slot), crew.isLocal || CrewRead.isCrewID(crew.id) else {
            return (URL(string: "kirocrew://"), URL(string: "http://localhost:\(port)/"))
        }
        if crew.isLocal { return (URL(string: "kirocrew://chat?sid=\(slot)"), URL(string: "http://localhost:\(port)/chat?sid=\(slot)")) }
        return (URL(string: "kirocrew://chat?crew=\(crew.id)&sid=\(slot)"),
                URL(string: "http://localhost:\(port)/chat?crew=\(crew.id)&crewSid=\(slot)"))
    }
}

import XCTest
@testable import MouseHerdr

/// Kiro Crew chats on the wheel, beside Herdr's agents and without them.
final class CrewWheelTests: XCTestCase {
    private let box = CrewRef(id: "box", name: "build-box")

    private func approval(_ id: String = "apr_1", _ command: String = "make deploy", blocked: String? = nil) -> CrewWait {
        .approval(CrewApproval(target: .local(id: id), tool: "Bash", command: command, blocked: blocked))
    }

    private func chat(_ key: String, _ state: CrewChat.State = .idle, _ wait: CrewWait? = nil, on crew: CrewRef = .local,
                      quiet minutes: Double = 1, parent: String? = nil) -> CrewChat {
        CrewChat(crew: crew, key: key, slot: key, title: "Chat \(key)", state: state, parent: parent,
                 lastActive: Date().addingTimeInterval(-minutes * 60), wait: wait)
    }

    private func herdr(_ id: String, _ status: String = "working") -> AgentInfo {
        AgentInfo(id: id, agent: "claude-code", status: status, space: "space-\(id)", tab: "1")
    }

    // MARK: What a chat offers

    func testARequestSaysWhereItRunsAndOffersAllowDenyAndOpen() {
        let a = AgentInfo(chat("1", .waiting, approval(), on: box))
        XCTAssertTrue(a.needsYou)
        XCTAssertEqual(a.choices, [.allow, .deny, .open])
        XCTAssertEqual(a.speech.options, ["Allow once on build-box", "Deny", "Open in Kiro Crew"])
        XCTAssertEqual(a.speech.text, "make deploy")
        XCTAssertEqual(a.permission?.tool, "Bash")
        XCTAssertEqual(a.space, "build-box", "the bubble's heading starts with the crew's name")
        XCTAssertEqual(a.headline, "Chat 1")
        XCTAssertEqual(AgentInfo(chat("1", .waiting, approval())).speech.options.first, "Allow once on this Mac")
        // Nothing in a command is taken for a list of choices, a prefix or a tool's name.
        let odd = AgentInfo(chat("1", .waiting, approval("apr_1", "approve: x (A · B)")))
        XCTAssertEqual(odd.speech.text, "approve: x (A · B)")
        XCTAssertEqual(odd.choices.count, odd.speech.options.count)
    }

    func testAllowIsOfferedOnlyForACommandThatIsShownWhole() {
        for command in [String(repeating: "word ", count: 400), String(repeating: "x\n", count: 40), "ls" + String(repeating: "\n", count: 60) + "make deploy"] {
            let a = AgentInfo(chat("1", .waiting, approval("apr_1", command)))
            XCTAssertEqual(a.choices, [.deny, .open])
            XCTAssertLessThanOrEqual(RingModel.textHeight(a.message, command: true), 280, "what is shown of it still fits")
        }
        let marked = AgentInfo(chat("1", .waiting, approval(blocked: "why")))
        XCTAssertEqual(marked.choices, [.deny, .open])
        XCTAssertTrue(marked.prompt.contains("why"))
        // The bubble is tall enough for everything that can be allowed.
        let most = AgentInfo(chat("1", .waiting, approval("apr_1", String(repeating: "x\n", count: 13) + "x")))
        XCTAssertEqual(most.choices.first, .allow)
        XCTAssertGreaterThan(RingModel.bubbleMetrics(for: most).textHeight, RingModel.textHeight(most.message, command: true))
        XCTAssertFalse(most.isLongQuestion, "there is no preview to grow from")
    }

    func testQuestionsAndTheRest() {
        let q = CrewQuestion(target: .local(id: "que_1", key: "q1"), text: "Which?", options: [.init(label: "A", hint: "first"), .init(label: "B", hint: "")])
        let asked = AgentInfo(chat("1", .waiting, .question(q)))
        XCTAssertEqual(asked.choices, [.option("A"), .option("B")])
        XCTAssertEqual(asked.hints, [1: "first"])
        let other = AgentInfo(chat("1", .waiting, .elsewhere("It has a form for you to fill in.")))
        XCTAssertEqual(other.choices, [.open])
        XCTAssertEqual(AgentInfo(chat("1", .running)).choices, [])
        XCTAssertEqual(AgentInfo(chat("1"), finished: true).status, "done")
    }

    func testWhichChatsGetAWedge() {
        var chats = [chat("wait", .waiting, approval(), quiet: 9999), chat("child", .running, parent: "busy"), chat("asks", .waiting, approval(), parent: "busy"),
                     chat("busy", .running, quiet: 9999), chat("old", quiet: 60 * 25), chat("pinned", quiet: 60 * 25)]
        XCTAssertEqual(Set(AgentInfo.chats(chats, finished: [], pinned: ["crew::pinned"]).map(\.id)),
                       ["crew::wait", "crew::asks", "crew::busy", "crew::pinned"])
        chats = (0..<30).map { chat("\($0)", quiet: Double($0)) } + [chat("there", on: box, quiet: 500)]
        let shown = AgentInfo.chats(chats, finished: [], pinned: [])
        XCTAssertEqual(shown.count, AgentInfo.mostQuietChats + 1)
        XCTAssertTrue(shown.contains { $0.id == "crew::0" } && shown.contains { $0.id == "crew:box:there" })
    }

    // MARK: Each without the other

    func testChatsAreShownWhateverHerdrDoes() {
        for state in [HerdrStatus.notInstalled, .notRunning, .unknown, .running(agents: 0)] {
            let model = RingModel()
            model.herdr = state
            model.crew = .running(chats: 1)
            model.layout([herdr("t1"), AgentInfo(chat("1"))].filter { state.isRunning == false || $0.crew != nil })
            XCTAssertNil(model.notice, "\(state)")
            XCTAssertTrue(model.slices.contains { $0.id == "crew::1" }, "\(state)")
            if state == .notInstalled || state == .notRunning { XCTAssertEqual(model.slices.count, 1, "Herdr's are no longer true") }
        }
    }

    func testHerdrIsShownWhateverKiroCrewDoes() {
        for state in [CrewStatus.off, .looking, .notInstalled, .notRunning, .notAnswering, .noLogin, .tooOld, .running(chats: 0)] {
            let model = RingModel()
            model.herdr = .running(agents: 1)
            model.crew = state
            model.layout([herdr("t1")])
            XCTAssertNil(model.notice, "\(state)")
            XCTAssertEqual(model.slices.map(\.id), ["t1"], "\(state)")
        }
    }

    func testWhatTheWheelSaysWhenThereIsNothingToShow() {
        func notice(_ herdr: HerdrStatus, _ crew: CrewStatus) -> RingModel.Notice? {
            let model = RingModel()
            (model.herdr, model.crew) = (herdr, crew)
            model.layout([])
            return model.notice
        }
        // Without Kiro Crew it says what it always has.
        XCTAssertEqual(notice(.notInstalled, .off), .notInstalled)
        XCTAssertEqual(notice(.notRunning, .off), .notRunning)
        XCTAssertEqual(notice(.running(agents: 0), .off), .empty)
        XCTAssertNil(notice(.unknown, .off))
        XCTAssertEqual(notice(.notInstalled, .notRunning)?.title, "Kiro Crew isn't running")
        XCTAssertEqual(notice(.notInstalled, .running(chats: 0))?.title, "No agents or chats")
        XCTAssertEqual(notice(.notRunning, .running(chats: 0)), .notRunning)
        XCTAssertNil(notice(.notInstalled, .looking), "it has not been heard from yet")
        XCTAssertEqual(notice(.notInstalled, .notInstalled)?.title, "Kiro Crew isn't installed")
        XCTAssertEqual(notice(.notInstalled, .noLogin)?.detail.contains("The Agents page says why"), true)
        XCTAssertFalse(RingModel.Notice.nothing(crew: .noLogin, onPage: true).detail.contains("Agents page"), "it is on that page")
    }

    func testTheLogDoesNotSpeakOfTheLogin() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mh-slow-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Log.override = dir.appendingPathComponent("log")
        defer { Log.override = nil; try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("kirocrew")
        try "#!/bin/sh\nexec sleep 5\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        _ = AgentWatcher.launch(tool.path, ["token", "--bearer", "--ttl", "15m"], timeout: 0.3)
        Log.drain()
        let log = try String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)
        XCTAssertTrue(log.contains("kirocrew token did not answer"), log)
        XCTAssertFalse(log.lowercased().contains("bearer"), log)
    }

    // MARK: The bubble

    /// The wheel's middle is at least 300 points from every edge of the screen, so these are the
    /// closest it comes to each edge and corner of a small one and a large one.
    private var rooms: [CGRect] {
        var rooms: [CGRect] = []
        for (width, height) in [(1280, 725), (1920, 1050)] as [(CGFloat, CGFloat)] {
            for x in [300, width / 2, width - 300] as [CGFloat] {
                for y in [300, height / 2, height - 300] as [CGFloat] {
                    rooms.append(CGRect(x: -x, y: -y, width: width, height: height))
                }
            }
        }
        return rooms
    }

    func testAllOfABubbleShowsAndIsHitWhereItIsSeen() throws {
        let commands = ["ls", "docker compose -f deploy/staging.yml up -d --build api worker && ./scripts/smoke-test.sh https://staging.example.com --retries 5",
                        String(repeating: "shasum -a 256 dist/app.zip >> sums.txt\n", count: 12)]
        for command in commands {
            for count in [1, 3, 8, 20] {
                let agents = (0..<count).map { AgentInfo(chat("\($0)", .waiting, approval("apr_\($0)", command))) }
                XCTAssertEqual(agents[0].choices.first, .allow)
                for room in rooms {
                    let ring = AgentRing(onScreen: false)
                    ring.room = room
                    var clock = Date()
                    ring.now = { clock }
                    ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: count))
                    look(ring, agents)
                    defer { ring.close() }
                    for slice in ring.model.slices {
                        for fromHub in [false, true] where !fromHub || slice.id == ring.model.centre {
                            ring.model.highlighted = nil
                            ring.model.bubble = nil
                            ring.model.onHub = false
                            let start = fromHub ? CGSize.zero : CGSize(width: CGFloat(cos(slice.mid)) * 180, height: CGFloat(sin(slice.mid)) * 180)
                            ring.follow(start)
                            ring.follow(start)
                            let at = "\(count) chats, \(room), \(slice.id), hub \(fromHub)"
                            XCTAssertEqual(ring.model.highlighted, slice.id, at)
                            let bubble = try XCTUnwrap(ring.model.bubble, at)
                            let rect = CrewBubble.rect(at: CGPoint(x: bubble.offset.width, y: bubble.offset.height), bubble.size)
                            XCTAssertTrue(room.contains(rect), at)
                            let middle: CGFloat = (slice.inner + slice.outer) / 2
                            let ofWedge = CGPoint(x: CGFloat(cos(slice.mid)) * middle, y: CGFloat(sin(slice.mid)) * middle)
                            XCTAssertEqual(bubble.toward == .zero, rect.contains(ofWedge), at)
                            if fromHub { XCTAssertFalse(CrewBubble.covers(hub: RingModel.hubRadius, rect), at) }
                            XCTAssertNil(ring.model.hoveredOption, "it only just came up: \(at)")
                            for _ in 0..<5 { clock += 0.2; ring.follow(CGSize(width: rect.minX + 2, height: rect.minY + 2)) }
                            for option in (0..<bubble.optionCount).reversed() {
                                let button = RingModel.optionRect(option, in: bubble)
                                XCTAssertTrue(CGRect(origin: .zero, size: bubble.size).contains(button), at)
                                for x in [button.minX + 6, button.midX, button.maxX - 6] {
                                    ring.follow(CGSize(width: rect.minX + x, height: rect.minY + button.midY))
                                    XCTAssertEqual(ring.model.hoveredOption, option, at)
                                    XCTAssertEqual(ring.model.highlighted, slice.id, at)
                                    XCTAssertFalse(ring.model.onHub, at)
                                    XCTAssertEqual(ring.model.bubble, bubble, at)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testAChatThatOnlyShowsItsTitleCanBeClickedThroughIt() throws {
        let agents = (0..<12).map { AgentInfo(chat("\($0)", .running)) }
        let ring = AgentRing(onScreen: false)
        ring.room = CGRect(x: -300, y: -300, width: 1280, height: 725)
        addTeardownBlock { ring.close() }
        var opened: [String] = []
        ring.onChoose = { opened.append($0.id) }
        ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: 12))
        for slice in ring.model.slices {
            ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: 12))
            let spot = CGSize(width: CGFloat(cos(slice.mid)) * 200, height: CGFloat(sin(slice.mid)) * 200)
            ring.follow(spot)
            ring.follow(spot)
            XCTAssertNotNil(ring.model.bubble)
            ring.choose()
            XCTAssertEqual(opened.last, slice.id)
        }
    }

    func testABubbleFitsOnALowScreen() {
        XCTAssertEqual(AgentInfo.roomForWords([1050, 800]), 280)
        XCTAssertEqual(AgentInfo.roomForWords([]), 280)
        let words = AgentInfo.roomForWords([1050, 540])
        let q = CrewQuestion(target: .local(id: "que_1", key: "q1"), text: "Which?", options: (1...CrewQuestion.most).map { .init(label: "\($0)", hint: "") })
        let asked = AgentInfo(chat("1", .waiting, .question(q))), metrics = RingModel.bubbleMetrics(for: asked)
        XCTAssertLessThanOrEqual(metrics.size.height - metrics.textHeight + 22 + words, 540 - 20)
    }

    func testAClickOnABubbleIsNotOneOnTheWedgeUnderIt() throws {
        let agents = (0..<12).map { AgentInfo(chat("\($0)", .waiting, approval("apr_\($0)"))) }
        let ring = AgentRing(onScreen: false)
        ring.room = CGRect(x: -640, y: -425, width: 1280, height: 725)
        addTeardownBlock { ring.close() }
        ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: 12))
        look(ring, agents)
        var opened = 0
        ring.onChoose = { _ in opened += 1 }
        ring.follow(CGSize(width: 0, height: 200))
        let bubble = try XCTUnwrap(ring.model.bubble)
        // On its words, which lie over the wheel here.
        let words = CGSize(width: bubble.offset.width + 150, height: bubble.offset.height - bubble.size.height / 2 + 30)
        XCTAssertLessThan(hypot(words.width, words.height), ring.model.outerRadius)
        ring.follow(words)
        ring.choose()
        XCTAssertTrue(ring.isOpen)
        XCTAssertEqual(opened, 0)
    }

    /// A pointer that walks as a hand moves it: 60 steps a second, at so many points a second.
    private final class Hand {
        let ring: AgentRing
        private(set) var at = CGSize.zero
        private var clock = Date()
        init(_ ring: AgentRing) { self.ring = ring; ring.now = { [unowned self] in self.clock } }
        func put(_ to: CGSize) { at = to; ring.follow(to) }
        func rest(_ seconds: TimeInterval) {
            let steps = max(1, Int((seconds / 0.2).rounded(.up)))
            for _ in 0..<steps { clock += seconds / Double(steps); ring.follow(at) }
        }
        /// The app stands still, and looks again only when a click comes in.
        func stall(_ seconds: TimeInterval) { clock += seconds }
        func walk(to end: CGSize, speed: CGFloat, each: () -> Void = {}) {
            let start = at, steps = max(1, Int(hypot(end.width - start.width, end.height - start.height) / speed * 60))
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                clock += 1.0 / 60
                put(CGSize(width: start.width + (end.width - start.width) * t, height: start.height + (end.height - start.height) * t))
                each()
            }
        }
        /// A click where the pointer is, or where it was not seen to go.
        func click(on spot: CGSize? = nil, right: Bool = false, pad: Bool = false) {
            let to = spot ?? at, point = CGPoint(x: ring.centre.x + to.width, y: ring.centre.y + to.height)
            if right { ring.pinAimed(at: point) } else { ring.choose(fromTrigger: pad, at: point) }
        }
        /// The middle of a button of the bubble that is up.
        func button(_ i: Int) -> CGSize {
            guard let b = ring.model.bubble else { return .zero }
            let r = RingModel.optionRect(i, in: b)
            return CGSize(width: b.offset.width - b.size.width / 2 + r.midX, height: b.offset.height - b.size.height / 2 + r.midY)
        }
        /// Point at something anew, as if the wheel had just opened there.
        func aim(_ to: CGSize) {
            ring.model.highlighted = nil
            ring.model.bubble = nil
            ring.model.onHub = false
            ring.model.sentOption = nil
            put(to)
            rest(0.01)
        }
    }

    private func spot(_ slice: RingModel.Slice, _ r: CGFloat) -> CGSize {
        CGSize(width: CGFloat(cos(slice.mid)) * r, height: CGFloat(sin(slice.mid)) * r)
    }

    /// Wheels at every edge and corner, with waiting and quiet chats mixed. Each request names its chat.
    private func eachWheel(_ body: (_ ring: AgentRing, _ hand: Hand, _ at: String) -> Void) {
        for (waiting, quiet) in [(1, 0), (2, 6), (3, 12), (4, 12), (8, 4), (20, 0)] {
            let agents = (0..<waiting).map { AgentInfo(chat("\($0)", .waiting, approval("apr_\($0)", "echo \($0)"))) }
                + (0..<quiet).map { AgentInfo(chat("q\($0)", $0 % 2 == 0 ? .running : .idle, quiet: Double($0 * 20))) }
            for room in rooms.prefix(9) {       // the small screen, where bubbles are moved the most
                let ring = AgentRing(onScreen: false)
                ring.room = room
                let hand = Hand(ring)
                ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: agents.count))
                look(ring, agents)
                body(ring, hand, "\(waiting) waiting, \(quiet) quiet, \(room)")
                ring.close()
            }
        }
    }

    func testEveryWayToAButtonEndsOnThatButton() {
        eachWheel { ring, hand, at in
            var allowed: [String] = []
            ring.onAnswer = { agent, option in allowed.append("\(agent.id) \(option)") }
            for slice in ring.model.slices where slice.agent.needsYou {
                for start in [spot(slice, 70), spot(slice, 180), spot(slice, slice.outer - 10)] + (slice.id == ring.model.centre ? [CGSize.zero] : []) {
                    for (speed, options) in [(120, [0]), (2500, [0, 1])] as [(CGFloat, [Int])] {
                        for option in options {
                            hand.aim(start)
                            hand.rest(1)
                            var held = ring.model.highlighted == slice.id
                            hand.walk(to: hand.button(option), speed: speed) { held = held && ring.model.highlighted == slice.id }
                            let what = "\(at), \(slice.id), from \(start) at \(speed) to \(option)"
                            XCTAssertTrue(held, what)
                            // One that came up under the pointer counts once that has left it.
                            if ring.model.hoveredOption == nil {
                                XCTAssertTrue(ring.model.tooSoon, what)
                                hand.click()
                                XCTAssertEqual(allowed, [], what)
                                hand.walk(to: hand.button(1 - option), speed: speed)
                                hand.walk(to: hand.button(option), speed: speed)
                            }
                            hand.click()
                            XCTAssertEqual(allowed, ["\(slice.id) \(option)"], what)
                            allowed = []
                        }
                    }
                }
            }
        }
    }

    func testNothingIsAllowedThatThereWasNoTimeToRead() {
        eachWheel { ring, hand, at in
            var allowed = 0, opened = 0
            ring.onAnswer = { _, _ in allowed += 1 }
            ring.onChoose = { _ in opened += 1 }
            for slice in ring.model.slices where slice.agent.needsYou {
                for start in [spot(slice, 70), spot(slice, 180), spot(slice, slice.outer - 10)] {
                    let what = "\(at), \(slice.id), \(start)"
                    // Straight to the button, and then waiting on it for as long as one likes.
                    hand.aim(start)
                    hand.walk(to: hand.button(0), speed: 2500)
                    hand.rest(5)
                    XCTAssertNil(ring.model.hoveredOption, what)
                    hand.click()
                    // A click meant for the wedge, with a hand that is not quite still.
                    hand.aim(start)
                    for i in 0..<60 { hand.walk(to: CGSize(width: start.width + CGFloat(i % 3) * 3, height: start.height + CGFloat(i % 2) * 3), speed: 120) }
                    let covered = ring.model.tooSoon
                    if covered || ring.model.hoveredOption != nil { hand.click() }
                    XCTAssertNil(ring.model.hoveredOption, what)
                    XCTAssertEqual(allowed, 0, what)
                    XCTAssertTrue(ring.isOpen, what)
                }
            }
            XCTAssertEqual(opened, 0, at)
        }
    }

    func testAPointerThatRestsOnAnotherWedgeAimsAtIt() {
        eachWheel { ring, hand, at in
            for from in ring.model.slices where from.agent.needsYou {
                for to in ring.model.slices {
                    hand.aim(spot(from, 180))
                    hand.rest(1)
                    let end = spot(to, 180)
                    hand.walk(to: end, speed: 400)
                    hand.rest(AgentRing.restingTime + 0.01)
                    if ring.model.highlighted == to.id { continue }
                    // Only a waiting chat's bubble can be in the way, that of the first or of one passed since.
                    let what = "\(at), \(from.id) to \(to.id), on \(ring.model.highlighted ?? "none")"
                    XCTAssertEqual(ring.model.aimed?.isOnTop, true, what)
                    guard let b = ring.model.bubble else { XCTFail(what); continue }
                    let rect = CrewBubble.rect(at: CGPoint(x: b.offset.width, y: b.offset.height), b.size)
                    XCTAssertTrue(rect.contains(CGPoint(x: end.width, y: end.height)), what)
                }
            }
        }
    }

    func testAClickOnAnotherWedgeCountsAtOnce() {
        eachWheel { ring, hand, at in
            var opened: [String] = [], pinned: [String] = [], allowed = 0
            ring.onChoose = { opened.append($0.id) }
            ring.onPin = { pinned.append($0.id) }
            ring.onAnswer = { _, _ in allowed += 1 }
            let agents = ring.model.slices.map(\.agent)
            guard let from = ring.model.slices.first(where: { $0.id == ring.model.centre }) else { return XCTFail(at) }
            for to in ring.model.slices {
                for right in [true, false] {
                    hand.aim(.zero)
                    hand.rest(1)
                    hand.walk(to: spot(to, 180), speed: 2500)
                    let what = "\(at), \(from.id) to \(to.id)"
                    // Unless a bubble lies there, whoever's it is.
                    if let b = ring.model.bubble, ring.model.aimed?.isOnTop == true,
                       CrewBubble.rect(at: CGPoint(x: b.offset.width, y: b.offset.height), b.size).contains(CGPoint(x: hand.at.width, y: hand.at.height)) { continue }
                    if right {
                        hand.click(right: true)
                        XCTAssertEqual(pinned.last, to.id, what)
                    } else {
                        hand.click()
                        XCTAssertEqual(opened.last, to.id, what)
                        ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: agents.count))
                        look(ring, agents)
                    }
                }
            }
            XCTAssertEqual(allowed, 0, at)
        }
    }

    func testARightClickNeverAnswersAChat() {
        let ring = AgentRing(onScreen: false)
        addTeardownBlock { ring.close() }
        ring.room = rooms[0]
        let hand = Hand(ring), agents = [AgentInfo(chat("1", .waiting, approval()))]
        var answered = 0, opened = 0
        ring.onAnswer = { _, _ in answered += 1 }
        ring.onChoose = { _ in opened += 1 }
        ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: 1))
        look(ring, agents)
        for option in 0...2 {
            hand.aim(.zero)
            hand.rest(1)
            hand.walk(to: hand.button(option), speed: 400)
            XCTAssertEqual(ring.model.hoveredOption, option)
            hand.click(right: true)
            XCTAssertTrue(ring.isOpen)
        }
        XCTAssertEqual(answered + opened, 0)
        hand.click()
        XCTAssertEqual(opened, 1)
    }

    func testAClickCountsWhereItWasMadeAndOnce() {
        eachWheel { ring, hand, at in
            var answers: [String] = [], opened: [String] = []
            ring.onAnswer = { agent, option in answers.append("\(agent.id) \(option)") }
            ring.onChoose = { opened.append($0.id) }
            let agents = ring.model.slices.map(\.agent)
            for from in ring.model.slices where from.agent.needsYou {
                // On Allow, and then a click made on Deny before the pointer was seen there.
                hand.aim(spot(from, 70))
                hand.rest(1)
                hand.walk(to: hand.button(1), speed: 2500)
                hand.walk(to: hand.button(0), speed: 2500)
                guard ring.model.hoveredOption == 0 else { XCTFail(at); continue }
                hand.click(on: hand.button(1))
                XCTAssertEqual(answers, ["\(from.id) 1"], at)
                answers = []
                // On another wedge, before the pointer was seen there: that one opens, and nothing
                // is answered that came up with the click.
                for to in ring.model.slices {
                    for r in [spot(to, 150), spot(to, to.outer - 3)] {
                        hand.aim(spot(from, 70))
                        guard let b = ring.model.bubble else { XCTFail(at); continue }
                        if CrewBubble.rect(at: CGPoint(x: b.offset.width, y: b.offset.height), b.size).contains(CGPoint(x: r.width, y: r.height)) { continue }
                        hand.click(on: r)
                        XCTAssertEqual(opened, [to.id], "\(at), \(from.id) to \(to.id)")
                        opened = []
                        if !ring.isOpen {
                            ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: agents.count))
                            look(ring, agents)
                        }
                    }
                }
                XCTAssertEqual(answers, [], at)
            }
        }
    }

    func testAClickThatLandsOnAHerdrAgentOpensItAndAnswersNothing() {
        func asking(_ id: String) -> AgentInfo {
            var a = herdr(id, "blocked")
            a.kind = "question"
            a.message = "answer: Which one? (First · Second · Third)"
            return a
        }
        let agents = (0..<4).map { AgentInfo(chat("\($0)", .waiting, approval("apr_\($0)"))) } + (0..<4).map { asking("t\($0)") }
        XCTAssertEqual(agents.last?.speech.options.count, 3)
        for room in rooms {
            let ring = AgentRing(onScreen: false)
            ring.room = room
            let hand = Hand(ring)
            func open() {
                ring.show(agents, herdr: .running(agents: 4), appInstalled: true, crew: .running(chats: 4))
                ring.update(agents, herdr: .running(agents: 4), appInstalled: true)
                look(ring, agents)
            }
            open()
            var answers = 0, opened: [String] = []
            ring.onAnswer = { _, _ in answers += 1 }
            ring.onChoose = { opened.append($0.id) }
            for from in ring.model.slices where from.agent.crew != nil {
                for to in ring.model.slices where to.agent.crew == nil {
                    for r in [90, 180, to.outer - 3] as [CGFloat] {
                        hand.aim(spot(from, 70))
                        let end = spot(to, r)
                        guard let b = ring.model.bubble else { XCTFail(); continue }
                        if CrewBubble.rect(at: CGPoint(x: b.offset.width, y: b.offset.height), b.size).contains(CGPoint(x: end.width, y: end.height)) { continue }
                        hand.click(on: end)
                        XCTAssertEqual(opened, [to.id], "\(room), \(from.id) to \(to.id) at \(r)")
                        opened = []
                        if ring.model.leaving || !ring.isOpen { ring.close(); open() }
                    }
                }
            }
            XCTAssertEqual(answers, 0)
            ring.close()
        }
    }

    func testTimeThatTheAppStoodStillIsNoTimeToRead() {
        let first = AgentInfo(chat("1", .waiting, approval("apr_1"))), second = AgentInfo(chat("1", .waiting, approval("apr_2")))
        let ring = AgentRing(onScreen: false)
        addTeardownBlock { ring.close() }
        ring.room = rooms[0]
        let hand = Hand(ring)
        var answered: [String] = []
        ring.onAnswer = { agent, _ in answered.append(agent.crew?.wait?.id ?? "") }
        ring.show([first], herdr: .notInstalled, appInstalled: false, crew: .running(chats: 1))
        look(ring, [first])
        hand.aim(.zero)
        hand.rest(1)
        hand.walk(to: CGSize(width: hand.button(0).width, height: hand.button(0).height - 50), speed: 400)
        look(ring, [second])        // and nothing is drawn or looked at for a while
        hand.stall(2)
        hand.click(on: hand.button(0))
        XCTAssertEqual(answered, [])
        hand.put(hand.button(0))
        hand.rest(1)
        hand.click()
        XCTAssertEqual(answered, [], "it came up under the pointer, as far as anybody knows")
        hand.walk(to: hand.button(1), speed: 400)
        hand.walk(to: hand.button(0), speed: 400)
        hand.click(pad: true)
        XCTAssertEqual(answered, [], "a tap on the pad is no answer")
        hand.stall(0.5)
        hand.click()
        XCTAssertEqual(answered, ["apr_2"], "it had been read before, and its button was lit")
    }

    func testARequestThatTakesTheLastOnesPlaceNeedsTheButtonEnteredAnew() {
        let first = AgentInfo(chat("1", .waiting, approval("apr_1"))), second = AgentInfo(chat("1", .waiting, approval("apr_2")))
        let ring = AgentRing(onScreen: false)
        addTeardownBlock { ring.close() }
        ring.room = rooms[0]
        let hand = Hand(ring)
        ring.show([first], herdr: .notInstalled, appInstalled: false, crew: .running(chats: 1))
        look(ring, [first])
        hand.aim(.zero)
        hand.rest(1)
        hand.walk(to: hand.button(0), speed: 400)
        XCTAssertEqual(ring.model.hoveredOption, 0)
        look(ring, [second])
        XCTAssertNil(ring.model.hoveredOption)
        hand.rest(5)
        XCTAssertNil(ring.model.hoveredOption)
        hand.walk(to: hand.button(1), speed: 400)
        hand.walk(to: hand.button(0), speed: 400)
        XCTAssertEqual(ring.model.hoveredOption, 0)
    }

    // MARK: Answering

    /// A wheel that is open and aimed at the first of these, whose crews have been looked at since.
    private func wheel(on agents: [AgentInfo]) -> AgentRing {
        let ring = AgentRing(onScreen: false)
        ring.show(agents, herdr: .notInstalled, appInstalled: false, crew: .running(chats: agents.count))
        ring.model.highlighted = agents[0].id
        look(ring, agents)
        addTeardownBlock { ring.close() }
        return ring
    }

    private func look(_ ring: AgentRing, _ agents: [AgentInfo], asked: Date = Date()) {
        ring.update(agents, crew: .running(chats: agents.count), asked: ["": asked, "box": asked])
    }

    /// Long enough for a question to have been read. The main thread stands still meanwhile, so the
    /// wheel does not start following the real pointer.
    private func read() { Thread.sleep(forTimeInterval: AgentRing.readingTime + 0.05) }

    func testAllowTakesAClickOnItsButton() {
        let agent = AgentInfo(chat("1", .waiting, approval()))
        let ring = wheel(on: [agent])
        var picks: [Int] = [], opened: [String] = []
        ring.onAnswer = { _, option in picks.append(option) }
        ring.onChoose = { opened.append($0.id) }
        XCTAssertNil(ring.model.hoveredOption, "nothing is picked out for the person")
        read()
        // A second tap on the pad, with the pointer resting on Allow.
        ring.model.hoveredOption = 0
        ring.choose(fromTrigger: true)
        XCTAssertEqual(picks, [])
        XCTAssertTrue(ring.isOpen)
        ring.choose()
        XCTAssertEqual(picks, [0])
        ring.choose()
        XCTAssertEqual(picks, [0], "one answer to a question")
        XCTAssertEqual(opened, [])
    }

    func testTheMiddleOfTheWheelOpensTheChat() {
        let ring = wheel(on: [AgentInfo(chat("1", .waiting, approval()))])
        var picks = 0, opened: [String] = []
        ring.onAnswer = { _, _ in picks += 1 }
        ring.onChoose = { opened.append($0.id) }
        read()
        ring.follow(.zero)
        XCTAssertTrue(ring.model.onHub)
        ring.choose()
        XCTAssertEqual(picks, 0)
        XCTAssertEqual(opened, ["crew::1"], "with no Herdr app on this Mac either")
    }

    func testAQuestionThatHasJustComeUpIsNotAnsweredByAClickMeantForTheOneBefore() {
        // The same command twice over, so that only the request's own id tells them apart.
        let first = AgentInfo(chat("1", .waiting, approval("apr_1"))), second = AgentInfo(chat("1", .waiting, approval("apr_2")))
        let ring = wheel(on: [first])
        var picks: [String] = []
        ring.onAnswer = { agent, _ in picks.append(agent.crew?.wait?.id ?? "") }
        read()
        look(ring, [second])
        ring.model.hoveredOption = 0
        ring.choose()
        XCTAssertEqual(picks, [])
        read()
        ring.choose()
        XCTAssertEqual(picks, ["apr_2"])
    }

    func testDenyDoesNotTurnIntoAllowUnderTheClick() {
        // The same request, of which more is known now.
        let blocked = AgentInfo(chat("1", .waiting, approval(blocked: "why"))), plain = AgentInfo(chat("1", .waiting, approval()))
        XCTAssertEqual(blocked.choices.first, .deny)
        let ring = wheel(on: [blocked])
        var picks = 0
        ring.onAnswer = { _, _ in picks += 1 }
        read()
        ring.model.hoveredOption = 0
        look(ring, [plain])
        ring.choose()
        XCTAssertEqual(picks, 0)
    }

    func testTheButtonsStayPutWhileTheWedgesShift() throws {
        let first = AgentInfo(chat("1", .waiting, approval())), second = AgentInfo(chat("2", .waiting, approval("apr_2", "ls")))
        let rest = (3..<9).map { AgentInfo(chat("\($0)", .running)) }
        let ring = wheel(on: [first, second] + rest)
        ring.model.highlighted = second.id
        look(ring, [first, second] + rest)
        let before = try XCTUnwrap(ring.model.bubble)
        look(ring, [first, second] + rest.dropLast(3))
        let after = try XCTUnwrap(ring.model.bubble)
        XCTAssertEqual(before.offset, after.offset)
        XCTAssertEqual(before.size, after.size)
    }

    func testAnAnsweredQuestionDoesNotLendItsButtonsToTheNext() {
        let first = AgentInfo(chat("1", .waiting, approval("apr_1"))), second = AgentInfo(chat("1", .waiting, approval("apr_2")))
        let ring = wheel(on: [first])
        ring.onAnswer = { _, _ in }
        read()
        ring.model.hoveredOption = 0
        ring.choose()
        XCTAssertEqual(ring.model.buttonState(0), .sending)
        look(ring, [second])
        XCTAssertEqual(ring.model.buttonState(0), .resting)
        ring.answered(first, option: 0, .delivered(late: false))
        XCTAssertEqual(ring.model.buttonState(0), .resting, "what became of the first says nothing of the second")
        // Nor when the second is being answered with the same button.
        read()
        ring.model.hoveredOption = 0
        ring.choose()
        XCTAssertEqual(ring.model.buttonState(0), .sending)
        ring.answered(first, option: 0, .delivered(late: false))
        XCTAssertEqual(ring.model.buttonState(0), .sending)
        ring.answered(second, option: 0, .delivered(late: false))
        XCTAssertEqual(ring.model.buttonState(0), .sent)
    }

    func testAnAnswerOnItsWayIsShownOnlyOnItsOwnQuestion() {
        let first = AgentInfo(chat("1", .waiting, approval("apr_1"))), second = AgentInfo(chat("1", .waiting, approval("apr_2")))
        let ring = wheel(on: [first])
        ring.answerOnItsWay = { $0.crew?.wait?.id == "apr_1" ? 0 : nil }
        look(ring, [second])
        XCTAssertEqual(ring.model.buttonState(0), .resting)
        look(ring, [first])
        XCTAssertEqual(ring.model.buttonState(0), .sending)
    }

    func testAnAnswerWaitsForItsCrewToBeLookedAt() {
        let here = AgentInfo(chat("1", .waiting, approval())), there = AgentInfo(chat("1", .waiting, approval(), on: box))
        let ring = AgentRing(onScreen: false)
        addTeardownBlock { ring.close() }
        let before = Date().addingTimeInterval(-1)
        ring.show([here, there], herdr: .running(agents: 0), appInstalled: true, crew: .running(chats: 1))
        ring.model.highlighted = there.id
        ring.update([here, there], herdr: .running(agents: 0), appInstalled: true)
        XCTAssertFalse(ring.model.canAnswer, "a look at Herdr says nothing of a crew")
        ring.update([here, there], crew: .running(chats: 1), asked: ["": Date(), "box": before])
        XCTAssertFalse(ring.model.canAnswer, "that look was begun before the wheel opened")
        ring.update([here, there], crew: .running(chats: 1), asked: ["": Date(), "box": Date()])
        XCTAssertTrue(ring.model.canAnswer)
    }

    func testNoReplyLocksTheButtonsUntilAnotherLookFindsTheSameQuestion() {
        let agent = AgentInfo(chat("1", .waiting, approval()))
        let ring = wheel(on: [agent])
        var picks = 0
        ring.onAnswer = { _, _ in picks += 1 }
        read()
        let early = Date()
        ring.model.hoveredOption = 0
        ring.choose()
        ring.answered(agent, option: 0, .unknown)
        XCTAssertEqual(ring.model.answerNote, "No reply, so it may have gone through. Looking again…")
        ring.choose()
        look(ring, [agent], asked: early)       // begun before the answer was given up on
        ring.choose()
        XCTAssertEqual(picks, 1)
        look(ring, [agent], asked: Date().addingTimeInterval(0.01))
        XCTAssertNil(ring.model.answerNote)
        ring.choose()
        XCTAssertEqual(picks, 2, "still asked, so the person may click again")
    }

    func testAWheelDoesNotWaitForKiroCrewBeforeItCloses() {
        let ring = wheel(on: [AgentInfo(chat("1", .waiting, approval()))])
        ring.onAnswer = { _, _ in }
        read()
        ring.model.hoveredOption = 1
        ring.choose()
        ring.dismiss()
        XCTAssertFalse(ring.isOpen)
    }

    func testNothingChangesPlacesWhileABubbleIsOpen() {
        let first = AgentInfo(chat("1", .waiting, approval())), busy = AgentInfo(chat("2", .running))
        let ring = wheel(on: [first, busy, herdr("t1")])
        XCTAssertNotNil(ring.model.bubble)
        let before = ring.model.slices.map(\.id)
        let new = AgentInfo(chat("9", .waiting, approval("apr_9"), quiet: 0))
        look(ring, [new, busy, first])
        XCTAssertEqual(ring.model.slices.map(\.id).filter { $0 != new.id }, before.filter { $0 != "t1" })
        XCTAssertEqual(ring.model.slices.last?.id, new.id)
        XCTAssertEqual(ring.model.aimed?.id, first.id)
        // A chat that has gone takes its bubble with it.
        look(ring, [busy])
        XCTAssertNil(ring.model.bubble)
    }
}

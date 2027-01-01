import Foundation
import CryptoKit

// OBS Studio as the switcher, over obs-websocket 5 (built into OBS Studio 28 and later,
// Tools > WebSocket Server Settings, port 4455). Set the switcher address to
// obs://<address of the OBS computer> and Custom Tools Video runs OBS the way it runs an ATEM:
// each OBS scene is a source, Next is OBS's preview scene (studio mode) and Live its
// program scene. Cut, Fade, Fade to Black, the T-bar, streaming and recording work.
// OBS has no keys, DSKs, aux outputs or macros, so those controls stay hidden.
//
// The OBS state is kept in the same ATEMState the rest of the app already reads (M/E 1
// only), so every view, the MCP tools and the volunteer surface work unchanged.

/// obs-websocket protocol helpers, kept free of networking so they can be tested.
public enum OBSProtocol {
    public static let defaultPort: UInt16 = 4455
    /// obs-websocket 5's RPC version.
    static let rpcVersion = 1
    /// Events we want: General (1), Scenes (4), Outputs (64), Transitions (16), Ui (1024).
    static let eventSubscriptions = 1 | 4 | 16 | 64 | 1024
    /// Messages bigger than this are dropped unread. A scene list is a few KB.
    static let maxMessageBytes = 4 << 20

    /// Reads a switcher address that names OBS: "obs://192.168.1.50" or "obs://192.168.1.50:4455".
    /// Nil for anything else (an ATEM address).
    public static func address(_ text: String) -> (host: String, port: UInt16)? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.lowercased().hasPrefix("obs://") else { return nil }
        let rest = t.dropFirst(6).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !rest.isEmpty, !rest.contains("@") else { return nil }
        if let colon = rest.lastIndex(of: ":"), !rest.hasPrefix("[") {
            let h = String(rest[..<colon])
            guard !h.isEmpty, let p = UInt16(rest[rest.index(after: colon)...]), p > 0 else { return nil }
            return (h, p)
        }
        return (rest, defaultPort)
    }

    public static func isOBS(_ text: String) -> Bool { address(text) != nil }

    /// The answer to OBS's password challenge, as obs-websocket 5 defines it:
    /// base64(sha256(base64(sha256(password + salt)) + challenge)).
    public static func authentication(password: String, salt: String, challenge: String) -> String {
        let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
        return Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
    }

    /// Gives each scene a source number that stays put: a scene keeps its number when scenes
    /// are moved in OBS (and when renamed, see `renamed`), so the volunteer's source row and
    /// each camera's input keep pointing at the right scene. New scenes take the lowest free
    /// number from 1. Scenes that are gone keep their number in case they come back.
    static func numbers(for scenes: [String], known: [String: Int]) -> [String: Int] {
        var out = known
        var used = Set(known.values)
        var next = 1
        for name in scenes where out[name] == nil {
            while used.contains(next) { next += 1 }
            guard next <= 999 else { break }
            out[name] = next
            used.insert(next)
        }
        return out
    }

    /// Scenes top to bottom as OBS shows them. GetSceneList counts sceneIndex from the bottom.
    static func sceneNames(_ list: Any?) -> [String] {
        guard let scenes = list as? [[String: Any]] else { return [] }
        return scenes
            .compactMap { s -> (Int, String)? in
                guard let n = s["sceneName"] as? String, !n.isEmpty, n.count <= 256 else { return nil }
                return ((s["sceneIndex"] as? Int) ?? 0, n)
            }
            .sorted { $0.0 > $1.0 }
            .map(\.1)
    }

    /// A short name for a tile: the first word, at most 8 characters.
    static func short(_ name: String) -> String {
        let word = name.split(separator: " ").first.map(String.init) ?? name
        return String(word.prefix(8)).uppercased()
    }

    /// The scene used for Fade to Black: one named Black (any case).
    static func blackScene(_ names: [String]) -> String? {
        names.first { $0.trimmingCharacters(in: .whitespaces).lowercased() == "black" }
    }
}

/// The OBS WebSocket server password, kept in this Mac's Keychain (never in the config file).
public enum OBSLogin {
    private static let item = KeychainLogin(service: "CueVideo OBS WebSocket password", account: "obs", userKey: "obsLoginSaved")

    /// Used in place of the Keychain by the tests, which can't open it on a build server.
    static var testPassword: String?

    static func password() -> String? { testPassword ?? item.load()?.password }

    /// Saves (or replaces) the password. Returns false if the Keychain refused.
    @discardableResult
    public static func save(password: String) -> Bool { item.save(user: "obs", password: password) }

    public static func clear() { item.clear() }

    /// Whether a password is saved, without opening it (so macOS never asks for the Mac's password).
    public static var isSaved: Bool { item.isSaved }
}

/// One connection to OBS. Runs on the ATEMClient's queue and writes into its state.
final class OBSLink {
    private weak var client: ATEMClient?
    private let queue: DispatchQueue
    let host: String
    let port: UInt16
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private var retryDelay = 1.0
    private var pingTimer: DispatchSourceTimer?

    private(set) var identified = false
    /// A password answer went out and OBS hasn't accepted it yet. If OBS hangs up now, the
    /// password was wrong (OBS closes with 4009, which not every macOS version reports).
    private var awaitingAuth = false
    private var studioMode = false
    private var cutTransition = "Cut"
    private var fadeTransition = "Fade"
    private var sceneNames: [String] = []
    /// The program scene before Fade to Black, to fade back to.
    private var beforeBlack: String?
    private var nextRequest = 0
    /// Waiting requests, by id: each gets OBS's whole answer (requestStatus and responseData).
    private var pending: [String: ([String: Any]) -> Void] = [:]

    private static let numbersKey = "obsSceneNumbers"
    private var numbers: [String: Int] {
        get { (UserDefaults.standard.dictionary(forKey: Self.numbersKey) as? [String: Int]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.numbersKey) }
    }

    init(client: ATEMClient, queue: DispatchQueue, host: String, port: UInt16) {
        self.client = client
        self.queue = queue
        self.host = host
        self.port = port
    }

    // MARK: Connection

    func start() {
        queue.async { self.open() }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.pingTimer?.cancel(); self.pingTimer = nil
            self.task?.cancel(with: .goingAway, reason: nil); self.task = nil
            self.session?.invalidateAndCancel(); self.session = nil
            self.identified = false
            self.failPending()
        }
    }

    private func open() {
        guard !stopped else { return }
        task?.cancel(with: .goingAway, reason: nil)
        identified = false
        awaitingAuth = false
        failPending()
        var c = URLComponents()
        c.scheme = "ws"; c.host = host; c.port = Int(port)
        guard let url = c.url else { client?.obsLink(self, .offline("That isn't an OBS address")); return }
        if session == nil {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 5
            session = URLSession(configuration: cfg)
        }
        guard let session else { return }
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = OBSProtocol.maxMessageBytes
        task = t
        client?.obsLink(self, .connecting)
        t.resume()
        receive(t)
        startPings()
    }

    /// Tries again after a short wait, waiting longer each time up to 10 seconds.
    private func retry(_ why: String) {
        guard !stopped else { return }
        task?.cancel(with: .goingAway, reason: nil); task = nil
        identified = false
        failPending()
        client?.obsLink(self, .offline(why))
        let wait = retryDelay
        retryDelay = min(10, retryDelay * 2)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, !self.stopped, self.task == nil else { return }
            self.open()
        }
    }

    /// Answers every waiting request with nothing, so whoever waits hears OBS is gone.
    private func failPending() {
        let waiting = pending
        pending.removeAll()
        for done in waiting.values { done([:]) }
    }

    private func startPings() {
        guard pingTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self, let task = self.task, self.identified else { return }
            task.sendPing { err in
                guard err != nil else { return }
                self.queue.async { if task === self.task { self.retry("OBS stopped answering") } }
            }
        }
        t.resume()
        pingTimer = t
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard t === self.task else { return }
                switch result {
                case .failure:
                    let code = t.closeCode.rawValue
                    if code == 4009 || (self.awaitingAuth && !self.identified) {
                        self.retry("OBS refused the password. Check it in Setup > Switcher.")
                    } else if code == 4010 || code == 4004 {
                        self.retry("This OBS is too old. Use OBS Studio 28 or later.")
                    } else {
                        self.retry("No answer from OBS at \(self.host):\(self.port). Is its WebSocket server on?")
                    }
                case .success(let m):
                    switch m {
                    case .string(let s): self.handle(Data(s.utf8))
                    case .data(let d): self.handle(d)
                    @unknown default: break
                    }
                    self.receive(t)
                }
            }
        }
    }

    private func sendJSON(_ op: Int, _ d: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: ["op": op, "d": d]),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    // MARK: Messages from OBS

    private func handle(_ data: Data) {
        guard data.count <= OBSProtocol.maxMessageBytes,
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let op = msg["op"] as? Int, let d = msg["d"] as? [String: Any] else { return }
        switch op {
        case 0: hello(d)
        case 2: identifiedNow()
        case 5: event(d)
        case 7:
            guard let id = d["requestId"] as? String, let done = pending.removeValue(forKey: id) else { return }
            done(d)
        case 9:
            guard let id = d["requestId"] as? String, let done = pending.removeValue(forKey: id) else { return }
            done(d)
        default: break
        }
    }

    private func hello(_ d: [String: Any]) {
        var identify: [String: Any] = ["rpcVersion": OBSProtocol.rpcVersion, "eventSubscriptions": OBSProtocol.eventSubscriptions]
        if let auth = d["authentication"] as? [String: Any],
           let salt = auth["salt"] as? String, let challenge = auth["challenge"] as? String {
            guard let password = OBSLogin.password(), !password.isEmpty else {
                retry("OBS wants its WebSocket password. Add it in Setup > Switcher.")
                return
            }
            identify["authentication"] = OBSProtocol.authentication(password: password, salt: salt, challenge: challenge)
            awaitingAuth = true
        }
        let version = (d["obsWebSocketVersion"] as? String) ?? "5"
        client?.obsUpdate(self) { s in
            s = ATEMState()
            s.product = "OBS Studio"
            s.version = "obs-websocket \(version)"
            s.hasStreaming = true
            s.hasRecording = true
        }
        sendJSON(1, identify)
    }

    private func identifiedNow() {
        identified = true
        awaitingAuth = false
        retryDelay = 1
        refreshScenes { [weak self] in
            guard let self else { return }
            self.client?.obsLink(self, .online)
        }
        request("GetStudioModeEnabled") { [weak self] r in
            guard let self, let r else { return }
            self.studioMode = (r["studioModeEnabled"] as? Bool) ?? false
            self.refreshScenes()
        }
        request("GetSceneTransitionList") { [weak self] r in
            guard let self, let list = r?["transitions"] as? [[String: Any]] else { return }
            for t in list {
                guard let name = t["transitionName"] as? String else { continue }
                switch t["transitionKind"] as? String {
                case "cut_transition": self.cutTransition = name
                case "fade_transition": self.fadeTransition = name
                default: break
                }
            }
        }
        request("GetStreamStatus") { [weak self] r in
            guard let self, let r else { return }
            let on = (r["outputActive"] as? Bool) ?? false
            self.client?.obsUpdate(self) { $0.streamStatus = on ? 4 : 0 }
        }
        request("GetRecordStatus") { [weak self] r in
            guard let self, let r else { return }
            let on = (r["outputActive"] as? Bool) ?? false
            self.client?.obsUpdate(self) { $0.recordStatus = on ? 1 : 0 }
        }
    }

    private func event(_ d: [String: Any]) {
        guard let type = d["eventType"] as? String else { return }
        let e = (d["eventData"] as? [String: Any]) ?? [:]
        switch type {
        case "CurrentProgramSceneChanged":
            if let n = e["sceneName"] as? String { setProgram(n) }
        case "CurrentPreviewSceneChanged":
            if let n = e["sceneName"] as? String, studioMode { setPreviewLocal(n) }
        case "StudioModeStateChanged":
            studioMode = (e["studioModeEnabled"] as? Bool) ?? false
            refreshScenes()
        case "SceneNameChanged":
            if let old = e["oldSceneName"] as? String, let new = e["sceneName"] as? String {
                var n = numbers
                if let id = n.removeValue(forKey: old), n[new] == nil { n[new] = id; numbers = n }
            }
            refreshScenes()
        case "SceneListChanged", "SceneCreated", "SceneRemoved":
            refreshScenes()
        case "SceneTransitionStarted":
            client?.obsUpdate(self) { $0.inTransition[0] = true }
        case "SceneTransitionEnded", "SceneTransitionVideoEnded":
            client?.obsUpdate(self) { $0.inTransition[0] = false; $0.position[0] = 0 }
        case "StreamStateChanged":
            let active = (e["outputActive"] as? Bool) ?? false
            let starting = (e["outputState"] as? String) == "OBS_WEBSOCKET_OUTPUT_STARTING"
            client?.obsUpdate(self) { $0.streamStatus = active ? 4 : (starting ? 2 : 0) }
        case "RecordStateChanged":
            let active = (e["outputActive"] as? Bool) ?? false
            let saved = (e["outputPath"] as? String).flatMap { $0.count <= 4096 ? $0 : nil }
            client?.obsUpdate(self) { s in
                s.recordStatus = active ? 1 : 0
                if !active, let saved, !saved.isEmpty { s.recordSaved = saved; s.recordFile = "" }
            }
        case "RecordFileChanged":
            if let path = e["newOutputPath"] as? String, path.count <= 4096 {
                client?.obsUpdate(self) { $0.recordFile = path }
            }
        case "ExitStarted":
            retry("OBS is closing")
        default: break
        }
    }

    /// Reads the scenes, program and preview from OBS.
    private func refreshScenes(_ then: (() -> Void)? = nil) {
        request("GetSceneList") { [weak self] r in
            guard let self, let r else { return }
            let names = OBSProtocol.sceneNames(r["scenes"])
            self.sceneNames = names
            let map = OBSProtocol.numbers(for: names, known: self.numbers)
            if map != self.numbers { self.numbers = map }
            let program = r["currentProgramSceneName"] as? String
            let preview = r["currentPreviewSceneName"] as? String
            self.client?.obsUpdate(self) { s in
                var inputs: [Int: ATEMInput] = [:]
                for n in names { if let id = map[n] { inputs[id] = ATEMInput(id: id, long: n, short: OBSProtocol.short(n)) } }
                s.inputs = inputs
                if let program, let id = map[program] { s.program[0] = id }
                if self.studioMode, let preview, let id = map[preview] { s.preview[0] = id }
                // Without studio mode Next is kept here; drop it if its scene is gone.
                if let p = s.preview[0], inputs[p] == nil { s.preview[0] = nil }
                self.finish(&s)
            }
            then?()
        }
    }

    private func id(_ scene: String) -> Int? { numbers[scene] }

    private func setProgram(_ scene: String) {
        guard let id = id(scene) else { refreshScenes(); return }
        if let black = OBSProtocol.blackScene(sceneNames), scene != black { beforeBlack = nil }
        client?.obsUpdate(self) { s in s.program[0] = id; self.finish(&s) }
    }

    private func setPreviewLocal(_ scene: String) {
        guard let id = id(scene) else { refreshScenes(); return }
        client?.obsUpdate(self) { s in s.preview[0] = id; self.finish(&s) }
    }

    /// Tally (1 program, 2 preview) and the Fade to Black light, from program and preview.
    private func finish(_ s: inout ATEMState) {
        var t: [Int: UInt8] = [:]
        if let p = s.program[0] { t[p, default: 0] |= 1 }
        if let p = s.preview[0] { t[p, default: 0] |= 2 }
        s.tally = t
        let black = OBSProtocol.blackScene(sceneNames).flatMap { numbers[$0] }
        s.ftbBlack[0] = black != nil && s.program[0] == black
    }

    // MARK: Requests

    private func request(_ type: String, _ data: [String: Any] = [:], _ done: (([String: Any]?) -> Void)? = nil) {
        guard let done else { requestFull(type, data, nil); return }
        requestFull(type, data) { d in
            let ok = ((d["requestStatus"] as? [String: Any])?["result"] as? Bool) ?? false
            done(ok ? ((d["responseData"] as? [String: Any]) ?? [:]) : nil)
        }
    }

    /// A request whose answer comes back whole, with OBS's reason when it fails. An empty
    /// answer means OBS isn't connected.
    private func requestFull(_ type: String, _ data: [String: Any], _ done: (([String: Any]) -> Void)?) {
        guard identified else { done?([:]); return }
        nextRequest += 1
        let id = "cv\(nextRequest)"
        if let done { pending[id] = done }
        var d: [String: Any] = ["requestType": type, "requestId": id]
        if !data.isEmpty { d["requestData"] = data }
        sendJSON(6, d)
    }

    /// Several requests that OBS runs in this order, one after another.
    private func batch(_ steps: [(String, [String: Any])]) {
        guard identified else { return }
        nextRequest += 1
        let reqs: [[String: Any]] = steps.map { step in
            var r: [String: Any] = ["requestType": step.0]
            if !step.1.isEmpty { r["requestData"] = step.1 }
            return r
        }
        sendJSON(8, ["requestId": "cv\(nextRequest)", "haltOnFailure": false, "executionType": 0, "requests": reqs])
    }

    private func sceneName(_ id: Int, _ s: ATEMState) -> String? {
        guard let name = s.inputs[id]?.long, sceneNames.contains(name) else { return nil }
        return name
    }

    /// Carries out one switcher command. Returns false for what OBS can't do, or when the
    /// command names a source OBS doesn't have. Runs on the client's queue.
    func perform(_ command: String, _ d: [UInt8], _ s: ATEMState) -> Bool {
        guard identified else { return false }
        func u16(_ i: Int) -> Int { i + 1 < d.count ? Int(d[i]) << 8 | Int(d[i + 1]) : 0 }
        let me = Int(d.first ?? 0)
        switch command {
        case "CPvI":
            guard me == 0, let name = sceneName(u16(2), s) else { return false }
            if studioMode {
                request("SetCurrentPreviewScene", ["sceneName": name])
            } else {
                setPreviewLocal(name)
            }
            return true
        case "CPgI":
            guard me == 0, let name = sceneName(u16(2), s) else { return false }
            batch([("SetCurrentSceneTransition", ["transitionName": cutTransition]),
                   ("SetCurrentProgramScene", ["sceneName": name])])
            return true
        case "DCut", "DAut":
            guard me == 0 else { return false }
            take(command == "DAut" ? fadeTransition : cutTransition, s)
            return true
        case "CTPs":
            guard me == 0, studioMode else { return false }
            let v = Double(u16(2)) / 10000
            request("SetTBarPosition", ["position": v, "release": v >= 0.999])
            return true
        case "FtbA":
            guard me == 0, let black = OBSProtocol.blackScene(sceneNames) else { return false }
            let current = s.program[0].flatMap { sceneName($0, s) }
            let target: String
            if current == black {
                guard let back = beforeBlack ?? s.preview[0].flatMap({ sceneName($0, s) }), back != black else { return false }
                target = back
            } else {
                beforeBlack = current
                target = black
            }
            batch([("SetCurrentSceneTransition", ["transitionName": fadeTransition]),
                   ("SetCurrentProgramScene", ["sceneName": target])])
            return true
        case "StrR":
            request(d.first == 1 ? "StartStream" : "StopStream")
            return true
        case "RcTM":
            request(d.first == 1 ? "StartRecord" : "StopRecord")
            return true
        default:
            // Keys, DSKs, aux, macros, transition style and rate: OBS has none of these here.
            return false
        }
    }

    /// Ends the recording file and starts the next (obs-websocket 5.5, OBS 30.2 or later, with
    /// Settings > Output > Recording > Automatic File Splitting on). Calls back with nil when
    /// done, or what went wrong.
    func split(_ done: @escaping (String?) -> Void) {
        guard identified else { done("OBS isn't connected."); return }
        requestFull("SplitRecordFile", [:]) { d in
            let status = d["requestStatus"] as? [String: Any]
            if (status?["result"] as? Bool) == true { done(nil); return }
            let code = status?["code"] as? Int ?? 0
            let comment = (status?["comment"] as? String).map { String($0.prefix(300)) } ?? ""
            switch code {
            case 204: done("This OBS can't split recordings. Update OBS to 30.2 or later.")
            case 501: done("OBS isn't recording.")
            case 0: done("OBS didn't answer.")
            default:
                done("OBS couldn't split the recording\(comment.isEmpty ? "" : ": \(comment)"). In OBS, turn on Settings > Output > Recording > Automatic File Splitting (split manually).")
            }
        }
    }

    func chapter(_ name: String) {
        guard identified else { return }
        request("CreateRecordChapter", ["chapterName": String(name.prefix(200))])
    }

    /// Next to Live with the given transition. In studio mode OBS swaps its own preview and
    /// program; without it, Next is ours, so it takes what was Live as a hardware panel would.
    private func take(_ transition: String, _ s: ATEMState) {
        guard let next = s.preview[0], let name = sceneName(next, s) else { return }
        if studioMode {
            batch([("SetCurrentSceneTransition", ["transitionName": transition]),
                   ("TriggerStudioModeTransition", [:])])
        } else {
            let was = s.program[0].flatMap { sceneName($0, s) }
            batch([("SetCurrentSceneTransition", ["transitionName": transition]),
                   ("SetCurrentProgramScene", ["sceneName": name])])
            if let was { setPreviewLocal(was) }
        }
    }
}

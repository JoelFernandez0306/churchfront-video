import Foundation
import Combine
import CueATEM

/// One sermon cut from the service recording. OBS writes it as its own file: Start sermon
/// splits the recording so a new file begins, End sermon splits it again, so the file in
/// between is the sermon with no cutting. The path is on the OBS computer.
struct SermonRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var preacher: String
    var started: Date
    var ended: Date?
    /// The sermon's file on the OBS computer, once OBS has named it.
    var file: String?
    /// Where it was uploaded, filled in by the upload step.
    var youtubeID: String?
    var note: String?
    /// The file OBS saved when the recording stopped after the sermon (on the OBS computer).
    var afterFile: String?
    /// The whole service joined into one file, on this Mac (in the recordings folder).
    var fullFile: String?
    /// Why the full-service file couldn't be made, if it couldn't.
    var joinProblem: String?

    var minutes: Int { Int(((ended ?? Date()).timeIntervalSince(started) / 60).rounded()) }
}

/// The Start sermon and End sermon buttons, from the app, Claude, or a button panel such as
/// Bitfocus Companion (through ControlServer's start_sermon and end_sermon tools).
final class SermonDesk: ObservableObject {
    static let shared = SermonDesk()

    /// Typed in before the service, used for the upload.
    @Published var title: String { didSet { UserDefaults.standard.set(title, forKey: "sermonTitle") } }
    @Published var preacher: String { didSet { UserDefaults.standard.set(preacher, forKey: "sermonPreacher") } }
    /// The sermon being recorded now.
    @Published private(set) var current: SermonRecord?
    /// Finished sermons, newest first.
    @Published private(set) var history: [SermonRecord] = []
    /// A Start or End is waiting on OBS.
    @Published private(set) var busy = false
    /// Joining the service into one file is running.
    @Published private(set) var joining = false
    private var wasRecording = false

    private var atem: ATEMClient { Booth.shared.atem }
    private var watch: AnyCancellable?
    /// The recording file in use just before Start split it, to tell OBS's next file apart.
    private var fileBeforeStart: String?
    private var waitingForFile = false

    static var historyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CueVideo", isDirectory: true).appendingPathComponent("sermons.json")
    }

    private init() {
        title = UserDefaults.standard.string(forKey: "sermonTitle") ?? ""
        preacher = UserDefaults.standard.string(forKey: "sermonPreacher") ?? ""
        if let data = try? Data(contentsOf: Self.historyURL),
           let saved = try? Self.decoder.decode([SermonRecord].self, from: data) {
            history = saved
        }
    }

    /// Starts following the recording. Called once the app is up.
    func attach() {
        guard watch == nil else { return }
        watch = atem.$state.receive(on: DispatchQueue.main).sink { [weak self] s in self?.recordingChanged(s) }
    }

    var inSermon: Bool { current != nil }

    // MARK: Start and End

    /// Starts the sermon: splits the recording so the sermon begins a new file, starting the
    /// recording first if it isn't running. `done` gets nil, or why it didn't.
    func start(_ done: @escaping (String?) -> Void = { _ in }) {
        guard current == nil else { done("A sermon is already being recorded."); return }
        guard !busy else { done("Still waiting on OBS."); return }
        guard atem.isOBS else { done("Start sermon needs OBS as the switcher (Setup > Switcher)."); return }
        guard atem.link == .online else { done("OBS isn't connected."); return }
        busy = true
        let split = { [weak self] in
            guard let self else { return }
            self.fileBeforeStart = self.atem.state.recordFile
            self.waitingForFile = true
            // Made before asking OBS, because OBS may name the new file before it answers.
            let name = self.title.trimmingCharacters(in: .whitespaces)
            self.current = SermonRecord(title: name, preacher: self.preacher.trimmingCharacters(in: .whitespaces), started: Date())
            self.atem.splitRecording { err in
                self.busy = false
                if let err { self.waitingForFile = false; self.current = nil; done(err); return }
                self.atem.addChapter(name.isEmpty ? "Sermon" : "Sermon: \(name)")
                done(nil)
            }
        }
        if atem.state.recording { split(); return }
        // Not recording yet: start, wait for OBS to say it's recording, then split.
        atem.setRecording(true)
        waitForRecording(tries: 25) { [weak self] ok in
            guard let self else { return }
            if ok { split() } else { self.busy = false; done("OBS didn't start recording.") }
        }
    }

    /// Ends the sermon: splits the recording again so the sermon's file is finished.
    func end(_ done: @escaping (String?) -> Void = { _ in }) {
        guard current != nil else { done("No sermon is being recorded."); return }
        guard !busy else { done("Still waiting on OBS."); return }
        busy = true
        atem.splitRecording { [weak self] err in
            guard let self else { return }
            self.busy = false
            if let err { done(err); return }
            self.atem.addChapter("After sermon")
            self.finish()
            done(nil)
        }
    }

    private func waitForRecording(tries: Int, _ done: @escaping (Bool) -> Void) {
        if atem.state.recording { done(true); return }
        guard tries > 0 else { done(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.waitForRecording(tries: tries - 1, done) }
    }

    /// OBS names the sermon's file when Start splits the recording, and names the finished
    /// file if the recording is stopped during the sermon.
    private func recordingChanged(_ s: ATEMState) {
        if waitingForFile, !s.recordFile.isEmpty, s.recordFile != fileBeforeStart {
            waitingForFile = false
            current?.file = s.recordFile
        }
        let stopped = wasRecording && !s.recording
        wasRecording = s.recording
        if current != nil, !s.recording, !busy {
            if current?.file == nil, !s.recordSaved.isEmpty { current?.file = s.recordSaved }
            current?.note = "The recording was stopped before End sermon."
            finish()
        }
        // The service is over: join its files into one, keeping the sermon's own file.
        if stopped, !s.recordSaved.isEmpty, var last = history.first, last.fullFile == nil, last.afterFile == nil,
           let ended = last.ended, Date().timeIntervalSince(ended) < 8 * 3600 {
            last.afterFile = s.recordSaved
            history[0] = last
            save()
            joinService()
        }
    }

    /// Joins the last sermon's service into one file: the part before the sermon, the sermon
    /// and the part after. Runs on its own after the recording stops; can be run again.
    func joinService(_ done: @escaping (String?) -> Void = { _ in }) {
        guard !joining else { done("Already joining."); return }
        guard let last = history.first, let sermon = last.file else { done("No recorded sermon to join."); return }
        let folder = Booth.shared.store.config.recordingsFolder
        guard !folder.isEmpty else {
            note(last.id, problem: "Set the recordings folder (Setup file: recordingsFolder) to join the service into one file.")
            done("Set recordingsFolder first: where this Mac sees OBS's recordings."); return
        }
        joining = true
        let id = last.id, after = last.afterFile
        Task {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            let sermonName = ServiceJoin.fileName(sermon)
            let parts = ServiceJoin.parts(sermon: sermonName, after: after.map(ServiceJoin.fileName), in: names)
            let urls = parts.compactMap { ServiceJoin.localURL($0, folder: folder) }
            var problem: String?
            var made: String?
            if !names.contains(sermonName) {
                problem = "\(sermonName) isn't in \(folder). Is the OBS computer's recordings folder shared and connected?"
            } else if parts.count < 2 {
                problem = "Only the sermon's file was found, so there's nothing to join."
            } else if !(await ServiceJoin.waitUntilWritten(urls)) {
                problem = "The recording files were still being written after two minutes. Try again later."
            } else {
                let outName = ServiceJoin.outputName(sermon: sermonName, taken: Set(names))
                let out = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(outName)
                problem = await ServiceJoin.join(urls, to: out)
                if problem == nil { made = out.path }
            }
            await MainActor.run {
                self.joining = false
                if let i = self.history.firstIndex(where: { $0.id == id }) {
                    self.history[i].fullFile = made ?? self.history[i].fullFile
                    self.history[i].joinProblem = problem
                    self.save()
                }
                done(problem)
            }
        }
    }

    private func note(_ id: UUID, problem: String) {
        guard let i = history.firstIndex(where: { $0.id == id }) else { return }
        history[i].joinProblem = problem
        save()
    }

    private func finish() {
        guard var done = current else { return }
        done.ended = Date()
        current = nil
        history.insert(done, at: 0)
        save()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    private func save() {
        guard let data = try? Self.encoder.encode(Array(history.prefix(200))) else { return }
        try? FileManager.default.createDirectory(at: Self.historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.historyURL, options: .atomic)
    }

    /// For Claude and button panels.
    func status() -> [String: Any] {
        func row(_ r: SermonRecord) -> [String: Any] {
            var o: [String: Any] = ["title": r.title, "preacher": r.preacher, "started": ISO8601DateFormatter().string(from: r.started), "minutes": r.minutes]
            if let e = r.ended { o["ended"] = ISO8601DateFormatter().string(from: e) }
            if let f = r.file { o["file"] = f }
            if let y = r.youtubeID { o["youtube"] = "https://youtu.be/\(y)" }
            if let n = r.note { o["note"] = n }
            if let f = r.fullFile { o["full_service_file"] = f }
            if let p = r.joinProblem { o["full_service_problem"] = p }
            return o
        }
        var out: [String: Any] = ["next_title": title, "next_preacher": preacher, "recording": atem.state.recording,
                                  "in_sermon": current != nil, "recent": history.prefix(5).map(row)]
        if let c = current { out["current"] = row(c) }
        return out
    }
}

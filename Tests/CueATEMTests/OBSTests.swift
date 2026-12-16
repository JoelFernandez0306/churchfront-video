import Foundation
import XCTest
@testable import CueATEM

/// OBS Studio as the switcher (OBS.swift). The protocol helpers are checked directly; the
/// end-to-end tests run the real client against Tools/fake_obs.py on this Mac.
final class OBSTests: XCTestCase {

    override func setUp() {
        UserDefaults.standard.removeObject(forKey: "obsSceneNumbers")
        OBSLogin.testPassword = nil
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "obsSceneNumbers")
        OBSLogin.testPassword = nil
    }

    // MARK: Protocol helpers

    /// The example in obs-websocket 5's protocol document: password "supersecretpassword".
    func testAuthenticationMatchesTheProtocolExample() {
        let auth = OBSProtocol.authentication(password: "supersecretpassword",
                                              salt: "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI=", // gitleaks:allow (public example)
                                              challenge: "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY=") // gitleaks:allow
        XCTAssertEqual(auth, "1Ct943GAT+6YQUUX47Ia/ncufilbe6+oD6lY+5kaCu4=") // gitleaks:allow
    }

    func testAddresses() {
        XCTAssertEqual(OBSProtocol.address("obs://192.168.1.50")?.host, "192.168.1.50")
        XCTAssertEqual(OBSProtocol.address("obs://192.168.1.50")?.port, 4455)
        XCTAssertEqual(OBSProtocol.address(" OBS://stream-pc.local:4460/ ")?.host, "stream-pc.local")
        XCTAssertEqual(OBSProtocol.address("obs://stream-pc.local:4460")?.port, 4460)
        XCTAssertNil(OBSProtocol.address("192.168.1.240"), "an ATEM address")
        XCTAssertNil(OBSProtocol.address("obs://"))
        XCTAssertNil(OBSProtocol.address("obs://host:notaport"))
        XCTAssertNil(OBSProtocol.address("obs://user:secret@host"), "passwords never go in the address")
    }

    func testScenesAreListedTopToBottom() {
        let list: [[String: Any]] = [["sceneIndex": 0, "sceneName": "Black"],
                                     ["sceneIndex": 2, "sceneName": "Center"],
                                     ["sceneIndex": 1, "sceneName": "Slides"]]
        XCTAssertEqual(OBSProtocol.sceneNames(list), ["Center", "Slides", "Black"])
        XCTAssertEqual(OBSProtocol.sceneNames("not a list"), [])
    }

    /// Moving or adding scenes in OBS must not change which number a scene has, or the
    /// volunteer's tiles and the cameras' inputs would point at the wrong scene.
    func testSceneNumbersStayPut() {
        let first = OBSProtocol.numbers(for: ["Center", "Left", "Slides"], known: [:])
        XCTAssertEqual(first, ["Center": 1, "Left": 2, "Slides": 3])
        let moved = OBSProtocol.numbers(for: ["Slides", "Baptism", "Center", "Left"], known: first)
        XCTAssertEqual(moved["Center"], 1)
        XCTAssertEqual(moved["Left"], 2)
        XCTAssertEqual(moved["Slides"], 3)
        XCTAssertEqual(moved["Baptism"], 4)
        // A removed scene keeps its number, so a new one doesn't take it.
        let removed = OBSProtocol.numbers(for: ["Center", "Walk-in"], known: moved)
        XCTAssertEqual(removed["Walk-in"], 5)
    }

    func testBlackSceneAndShortNames() {
        XCTAssertEqual(OBSProtocol.blackScene(["Center", " black "]), " black ")
        XCTAssertNil(OBSProtocol.blackScene(["Center", "Blackout"]))
        XCTAssertEqual(OBSProtocol.short("Center Camera"), "CENTER")
        XCTAssertEqual(OBSProtocol.short("ProPresenter"), "PROPRESE")
    }

    // MARK: Against the pretend OBS

    private func wait(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Starts Tools/fake_obs.py on a free port and returns it with the port.
    private func fakeOBS(_ args: [String]) throws -> (Process, UInt16) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("Tools/fake_obs.py").path
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("python3 is not installed") }
        let port = UInt16.random(in: 20000...40000)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script, String(port)] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        addTeardownBlock { p.terminate() }
        // python3 can take seconds to start on a fresh machine (the first run of the test that
        // uses it failed after a fixed 0.8 s wait), so wait until the port answers instead.
        let end = Date().addingTimeInterval(15)
        while Date() < end, !Self.listening(port) { Thread.sleep(forTimeInterval: 0.1) }
        guard Self.listening(port) else { throw NSError(domain: "OBSTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "fake_obs.py didn't start within 15 seconds"]) }
        return (p, port)
    }

    /// True when something on 127.0.0.1 accepts a connection on the port.
    private static func listening(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// The scenes fake_obs.py has, top to bottom, get numbers 1 to 7.
    private enum Scene { static let center = 1, left = 2, right = 3, slides = 4, black = 7 }

    /// Without studio mode, Next is kept by the app and Cut or Fade puts it on Live.
    func testNextAndLiveWithoutStudioMode() throws {
        let (_, port) = try fakeOBS([])
        let atem = ATEMClient()
        atem.connect("obs://127.0.0.1:\(port)")
        addTeardownBlock { atem.disconnect() }
        wait(5) { atem.link == .online && atem.state.inputs.count == 7 }
        XCTAssertEqual(atem.link, .online)
        XCTAssertEqual(atem.state.product, "OBS Studio")
        XCTAssertEqual(atem.state.inputs[Scene.slides]?.long, "ProPresenter")
        XCTAssertEqual(atem.state.program[0], Scene.center)
        XCTAssertTrue(atem.state.hasStreaming && atem.state.hasRecording)

        atem.setPreview(Scene.slides)
        wait(2) { atem.state.preview[0] == Scene.slides }
        XCTAssertEqual(atem.state.preview[0], Scene.slides)
        XCTAssertEqual(atem.state.tally[Scene.slides], 2)

        atem.cut()
        wait(3) { atem.state.program[0] == Scene.slides }
        XCTAssertEqual(atem.state.program[0], Scene.slides)
        XCTAssertEqual(atem.state.preview[0], Scene.center, "what was Live comes back to Next")
        XCTAssertEqual(atem.state.tally[Scene.slides], 1)

        atem.fadeToBlack()
        wait(3) { atem.state.program[0] == Scene.black }
        XCTAssertEqual(atem.state.ftbBlack[0], true)
        atem.fadeToBlack()
        wait(3) { atem.state.program[0] == Scene.slides }
        XCTAssertEqual(atem.state.program[0], Scene.slides, "Fade to Black again brings back what was Live")
        XCTAssertEqual(atem.state.ftbBlack[0], false)

        atem.setStreaming(true)
        atem.setRecording(true)
        wait(3) { atem.state.streaming && atem.state.recording }
        XCTAssertTrue(atem.state.streaming)
        XCTAssertTrue(atem.state.recording)

        // OBS has no keys or aux outputs: these are not sent, and say so in the log.
        atem.setAux(0, Scene.left)
        wait(1) { atem.sentLog.last?.command == "CAuS" }
        XCTAssertEqual(atem.sentLog.last?.sent, false)
    }

    /// With studio mode and a password, Next is OBS's preview and Fade runs OBS's transition.
    func testStudioModeWithPassword() throws {
        let (_, port) = try fakeOBS(["--studio", "--password", "booth-test"])
        OBSLogin.testPassword = "booth-test"
        let atem = ATEMClient()
        atem.connect("obs://127.0.0.1:\(port)")
        addTeardownBlock { atem.disconnect() }
        wait(5) { atem.link == .online && atem.state.preview[0] == Scene.left }
        XCTAssertEqual(atem.state.program[0], Scene.center)
        XCTAssertEqual(atem.state.preview[0], Scene.left)

        atem.setPreview(Scene.right)
        wait(3) { atem.state.preview[0] == Scene.right }
        XCTAssertEqual(atem.state.preview[0], Scene.right, "OBS reported the new preview")

        atem.auto()
        wait(3) { atem.state.program[0] == Scene.right }
        XCTAssertEqual(atem.state.program[0], Scene.right)
        wait(2) { atem.state.preview[0] == Scene.center }
        XCTAssertEqual(atem.state.preview[0], Scene.center)
    }

    /// Start sermon and End sermon split the recording; OBS names each new file.
    func testSplitRecording() throws {
        let (_, port) = try fakeOBS([])
        let atem = ATEMClient()
        atem.connect("obs://127.0.0.1:\(port)")
        addTeardownBlock { atem.disconnect() }
        wait(5) { atem.link == .online && !atem.state.inputs.isEmpty }

        var answer: String?? = .none
        atem.splitRecording { answer = .some($0) }
        wait(3) { answer != nil }
        XCTAssertEqual(answer, .some("OBS isn't recording."))

        atem.setRecording(true)
        wait(3) { atem.state.recording }
        answer = .none
        atem.splitRecording { answer = .some($0) }
        wait(3) { answer != nil && !atem.state.recordFile.isEmpty }
        XCTAssertEqual(answer, .some(nil))
        XCTAssertTrue(atem.state.recordFile.hasSuffix("10-02-00.mp4"), atem.state.recordFile)

        atem.setRecording(false)
        wait(3) { !atem.state.recording }
        XCTAssertTrue(atem.state.recordSaved.hasSuffix("10-02-00.mp4"), atem.state.recordSaved)
    }

    func testSplitTurnedOffInOBSSaysWhatToChange() throws {
        let (_, port) = try fakeOBS(["--no-split"])
        let atem = ATEMClient()
        atem.connect("obs://127.0.0.1:\(port)")
        addTeardownBlock { atem.disconnect() }
        wait(5) { atem.link == .online && !atem.state.inputs.isEmpty }
        atem.setRecording(true)
        wait(3) { atem.state.recording }
        var answer: String?? = .none
        atem.splitRecording { answer = .some($0) }
        wait(3) { answer != nil }
        XCTAssertTrue((answer ?? nil)?.contains("Automatic File Splitting") ?? false, "\(String(describing: answer))")
    }

    func testWrongPasswordSaysSo() throws {
        let (_, port) = try fakeOBS(["--password", "right"])
        OBSLogin.testPassword = "wrong"
        let atem = ATEMClient()
        atem.connect("obs://127.0.0.1:\(port)")
        addTeardownBlock { atem.disconnect() }
        wait(5) { if case .offline = atem.link { return true } else { return false } }
        guard case .offline(let why) = atem.link else { return XCTFail("expected offline, got \(atem.link)") }
        XCTAssertTrue(why.contains("password"), why)
    }
}

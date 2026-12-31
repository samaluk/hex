import XCTest
@testable import HEX

final class KirinkiTests: XCTestCase {
    func testIndependentChoiceAndBudget() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ultra = MultilingualParakeetSettings(defaults: defaults)
        ultra.isEnabled = true
        XCTAssertEqual(KeyboardSpeechModel.selected(in: defaults), .automatic)
        func plan() -> KeyboardParakeetPlan {
            KeyboardParakeetPlan.current(defaults: defaults, preferred: ["es-CL"], physicalMemory: 6 << 30,
                                        v2Downloaded: false, ultraDownloaded: true)
        }
        XCTAssertEqual(plan().modelChoice?.model, .parakeetUltra)
        defaults.set("kirinki", forKey: KeyboardSpeechModel.key)
        XCTAssertEqual(plan(), .off)
        XCTAssertEqual(KeyboardSpeechModel.selected(in: UserDefaults(suiteName: suite)), .kirinki)
        XCTAssertTrue(ultra.isEnabled)
        defaults.set("unknown", forKey: KeyboardSpeechModel.key)
        XCTAssertEqual(KeyboardSpeechModel.selected(in: defaults), .automatic)
        XCTAssertEqual(plan().modelChoice?.model, .parakeetUltra)
        XCTAssertEqual(KeyboardParakeetBudget.requiredLimit, 131 << 20)
        XCTAssertFalse(KirinkiStore.permits(available: 0, loaded: false))
        XCTAssertFalse(KirinkiStore.permits(available: 27 << 20, loaded: true))
        XCTAssertFalse(KirinkiStore.permits(available: 39 << 20, loaded: false))
        XCTAssertTrue(KirinkiStore.permits(available: 28 << 20, loaded: true))
        XCTAssertTrue(KirinkiStore.permits(available: 40 << 20, loaded: false))
    }

    func testOverlapKeepsRealStopsAndRepetitions() {
        XCTAssertEqual(KirinkiWindows.reconcile("We finally found.", "finally found the bridge."),
                       "We finally found the bridge.")
        XCTAssertEqual(KirinkiWindows.reconcile("Send it tonight.", "it tonight. Call me."),
                       "Send it tonight. Call me.")
        XCTAssertEqual(KirinkiWindows.reconcile("Wait, wait.", "Wait, wait. I forgot."),
                       "Wait, wait. I forgot.")
    }

    func testWindowBoundaries() {
        let window = KirinkiWindows.window
        var samples = [Float](repeating: 0.2, count: window)
        XCTAssertEqual(KirinkiWindows.cut(samples, final: false), .init(end: window, advance: 64_000))
        samples.replaceSubrange(61_000..<64_000, with: repeatElement(0, count: 3_000))
        let pause = KirinkiWindows.cut(samples, final: false)
        XCTAssertTrue((61_000..<64_000).contains(pause.end))
        XCTAssertEqual(pause.end, pause.advance)
        XCTAssertEqual(KirinkiWindows.cut(samples, final: true), .init(end: window, advance: window))
    }

    func testOfflineFixtures() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEX_KIRINKI_FIXTURES"] else {
            throw XCTSkip("Provide global.zip, es.wav, en.wav and mixed.wav")
        }
        let root = URL(fileURLWithPath: path)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        XCTAssertThrowsError(try KirinkiInstaller.prepare(archive: root.appendingPathComponent("es.wav"), destination: destination))
        XCTAssertFalse(KirinkiStore.installed(at: destination))
        try KirinkiInstaller.prepare(archive: root.appendingPathComponent("global.zip"), destination: destination)
        let model = try KirinkiRecognizer(directory: destination)
        for (name, words) in [("es", ["hola", "días"]), ("en", ["blue train", "tomorrow"]), ("mixed", ["hola", "train"])] {
            let text = try await model.recognize(root.appendingPathComponent(name + ".wav"))
            for word in words { XCTAssertTrue(text.lowercased().contains(word), "Missing fixture word in " + name) }
        }
        guard let corpus = ProcessInfo.processInfo.environment["HEX_KIRINKI_TURNS"] else { return }
        let turns = URL(fileURLWithPath: corpus)
        let references = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: turns.appendingPathComponent("references.json")))
        for name in references.keys.sorted() {
            let url = turns.appendingPathComponent(name + ".wav")
            let start = Date()
            let text = try await model.recognize(url)
            XCTAssertFalse(text.isEmpty)
            // Only opt-in generated test files, never microphone input.
            try text.write(to: turns.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
            print("Kirinki fixture", name, Date().timeIntervalSince(start))
        }
    }
}

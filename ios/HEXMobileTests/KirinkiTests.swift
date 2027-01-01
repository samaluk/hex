import AVFAudio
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
        XCTAssertTrue(KirinkiStore.permitsWindow(footprint: 42 << 20, available: 35 << 20))
        XCTAssertFalse(KirinkiStore.permitsWindow(footprint: 43 << 20, available: 34 << 20))
        XCTAssertFalse(KirinkiStore.permitsWindow(footprint: 12 << 20, available: 27 << 20))
    }

    func testWindowAdmissionDefersTheObservedWarning() {
        let mib = 1 << 20
        let limit = 77 * mib
        let beforeWarning = 447 * mib / 10
        XCTAssertTrue(KirinkiStore.permits(available: limit - beforeWarning, loaded: true))
        XCTAssertFalse(KirinkiStore.permitsWindow(footprint: beforeWarning, available: limit - beforeWarning))
        let minimum = limit / 5 + 19 * mib
        XCTAssertTrue(KirinkiStore.permitsWindow(footprint: limit - minimum, available: minimum))
        XCTAssertFalse(KirinkiStore.permitsWindow(footprint: limit - minimum + 1, available: minimum - 1))
    }

    func testOfflineFallbackNeverDownloadsOrChecksConnectivity() async throws {
        let primary = SpeechLanguage(locale: Locale(identifier: "en-US"), module: .speech)
        for installed: SpeechModuleKind? in [.speech, .dictation, nil] {
            let steps = SpeechModelInstall.Steps(
                dictationEquivalent: { $0 },
                status: { $0.module == installed ? .installed : .downloadable },
                download: { _, _ in XCTFail("No downloads in the keyboard fallback") },
                isOnline: { XCTFail("No connectivity check"); return false }
            )
            let choice = try await SpeechModelInstall.installedOnly(primary, steps: steps)
            XCTAssertEqual(choice?.module, installed)
            if let choice { XCTAssertEqual(choice.locale, primary.locale) }
        }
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
            let url = root.appendingPathComponent(name + ".wav")
            let text = try await model.recognize(url)
            try await compareStream(model, url: url, expected: text)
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
            let seconds = Date().timeIntervalSince(start)
            XCTAssertEqual(text.isEmpty, references[name]?.isEmpty, name)
            try await compareStream(model, url: url, expected: text)
            // Only opt-in generated test files, never microphone input.
            try text.write(to: turns.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
            print("Kirinki fixture", name, seconds)
        }
    }

    /// Repacketize the generated 16 kHz clips as the keyboard receives them. The
    /// writer can outpace inference, so this also exercises a backlog at Stop.
    private func compareStream(_ model: KirinkiRecognizer, url: URL, expected: String) async throws {
        let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 1024))
        let samples = try XCTUnwrap(block.int16ChannelData?[0])
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: output) }
        let file = try KeyboardPCMFile(url: output, inputSampleRate: input.processingFormat.sampleRate)
        let progress = KirinkiWindows.Progress()
        defer { progress.cancel() }
        let stream = Task {
            try await model.recognize(output, progress: progress, before: {}, after: {}, preview: { _ in })
        }
        while input.framePosition < input.length {
            try input.read(into: block)
            guard block.frameLength > 0 else { throw KirinkiWindows.Failure.invalidRecording }
            file.append(Data(bytes: samples, count: Int(block.frameLength) * 2)) { progress.wrote($0) }
        }
        progress.finish(try file.finish())
        let streamed = try await stream.value
        XCTAssertEqual(streamed, expected, url.lastPathComponent)
    }
}

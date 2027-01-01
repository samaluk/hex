import Darwin
import Foundation

@MainActor
final class KeyboardKirinki {
    static let shared = KeyboardKirinki()
    private var recognizer: KirinkiRecognizer?
    private var loading: Task<Void, Never>?
    private var prediction: Task<String, Error>?
    private var stream: KirinkiWindows.Progress?
    private weak var liveTurn: Turn?
    private var warned = false
    private let guardrail = ParakeetLoadGuard(model: "keyboardKirinki", defaults: KeyboardBridge.sharedDefaults ?? .standard)

    private init() { guardrail.noteLaunch() }

    private func report(_ message: String) {
        KeyboardBridge.sharedDefaults?.set(message, forKey: KeyboardSpeechModel.statusKey)
    }

    func release(memoryWarning: Bool = false) {
        if memoryWarning { KeyboardProbeLog.shared.write("kirinki memory warning \(KeyboardProbeLog.memory())") }
        warned = warned || memoryWarning
        loading?.cancel()
        liveTurn?.cancel()
        prediction?.cancel()
        recognizer = nil
        if memoryWarning && KeyboardSpeechModel.usesKirinki { report("Memory warning. Will try offline Apple Speech.") }
    }

    var working: Bool { loading != nil || prediction != nil }

    nonisolated private static func headroom(_ memory: KeyboardParakeet.Memory) -> Int {
        var available = memory.available
        #if DEBUG && targetEnvironment(simulator)
        // Replay #2710's budget at admission only. Simulator does not enforce jetsam.
        if available == 0 { available = max(0, (77 << 20) - memory.footprint) }
        #endif
        return available
    }

    func warmUp(memoryWarned: Bool) {
        let before = KeyboardParakeet.memory()
        if before.available > 0 {
            KeyboardParakeetSettings().recordKeyboardLimit(before.footprint + before.available)
        }
        guard !working, KeyboardSpeechModel.usesKirinki else { return }
        KeyboardProbeLog.shared.write("kirinki admission \(before)")
        guard KeyboardSpeechModel.language != nil, KirinkiStore.installed() else {
            release()
            return report("Unavailable. Will try offline Apple Speech.")
        }
        guard !warned, !memoryWarned, !guardrail.lastLoadWasInterrupted else {
            release()
            return report("Load paused for safety. Will try offline Apple Speech.")
        }
        guard recognizer == nil else { return report("Ready in keyboard.") }
        guard KirinkiStore.permits(available: Self.headroom(before), loaded: false) else {
            return report("Too little free memory. Will try offline Apple Speech.")
        }
        report("Loading in keyboard…")
        loading = Task {
            defer { loading = nil }
            guardrail.begin()
            defer { guardrail.end(loaded: recognizer != nil) }
            let sampler = FootprintPeak()
            sampler.start()
            let start = Date()
            defer { log("load", before, sampler.stop(), start) }
            do {
                let model = try await Task.detached(priority: .utility) {
                    let model = try autoreleasepool { try KirinkiRecognizer(directory: KirinkiStore.directory) }
                    Self.trimIfTight()
                    return model
                }.value
                guard !Task.isCancelled, KeyboardSpeechModel.usesKirinki else { return }
                recognizer = model
                report("Ready in keyboard.")
            } catch {
                report("Couldn’t load Kirinki. Will try offline Apple Speech.")
            }
        }
    }

    /// One recording owns one stream. Discard, Send or a new keyboard never hands
    /// a partial transcript to the next recording, even if Core ML is still busy.
    @MainActor
    final class Turn {
        let progress: KirinkiWindows.Progress
        let task: Task<String, Error>
        weak var preview: LiveDictationText?

        init(progress: KirinkiWindows.Progress, task: Task<String, Error>, preview: LiveDictationText?) {
            self.progress = progress
            self.task = task
            self.preview = preview
        }

        func finish(frames: Int64) {
            preview = nil
            progress.finish(frames)
        }

        func cancel() {
            preview = nil
            task.cancel()
            progress.cancel()
        }

        deinit {
            task.cancel()
            progress.cancel()
        }
    }

    func begin(_ url: URL, preview: LiveDictationText?) -> Turn? {
        guard !warned, recognizer != nil || loading != nil,
              prediction == nil || (stream != nil && prediction?.isCancelled == true),
              KeyboardSpeechModel.usesKirinki,
              KeyboardSpeechModel.language != nil else { return nil }
        let settings = LiveDictationSettings()
        if settings.leftover != nil { settings.leftover = nil }
        let progress = KirinkiWindows.Progress()
        let previous = prediction
        stream = progress
        let task = Task {
            defer {
                if stream === progress {
                    prediction = nil
                    stream = nil
                }
            }
            // Send can start a fresh recording before the old prediction unwinds.
            // Let the WAV grow during that drain or an in-flight cold load.
            if let previous { _ = await previous.result }
            if let loading { await loading.value }
            try Task.checkCancellation()
            guard let recognizer else { throw KirinkiWindows.Failure.unavailable }
            return try await recognizer.recognize(url, progress: progress, before: Self.beforeWindow,
                                                  after: Self.afterWindow) { [weak self] text in
                guard !Task.isCancelled, let turn = self?.liveTurn, turn.progress === progress,
                      let preview = turn.preview else { return }
                if preview.transcript == nil {
                    let words = settings.liveWords(translating: DictationTranslationSettings().isEnabled,
                                                   fieldTakesTyping: preview.fieldTakesTyping())
                    preview.begin(showsPreview: words.showsPreview, typesIntoField: words.typesIntoField)
                }
                preview.update(LiveTranscript(settled: text))
            }
        }
        prediction = task
        let turn = Turn(progress: progress, task: task, preview: settings.wantsLiveWords ? preview : nil)
        liveTurn = turn
        return turn
    }

    /// Return unused allocator pages between windows while there is still time
    /// before the next one. Never count requested relief as available memory.
    nonisolated private static func trimIfTight() {
        if !KirinkiStore.permits(available: headroom(KeyboardParakeet.memory()), loaded: false) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    nonisolated private static func checkWindow() throws {
        try Task.checkCancellation()
        trimIfTight()
        let memory = KeyboardParakeet.memory()
        guard KirinkiStore.permitsWindow(footprint: memory.footprint, available: headroom(memory)) else {
            KeyboardProbeLog.shared.write("kirinki window rejected \(memory)")
            throw KirinkiWindows.Failure.lowMemory
        }
    }

    // The interrupted-load guard covers only the time spent in Core ML.
    // Being suspended while waiting for microphone input is not a failed load.
    nonisolated private static func beforeWindow() throws {
        try checkWindow()
        ParakeetLoadGuard(model: "keyboardKirinki", defaults: KeyboardBridge.sharedDefaults ?? .standard).begin()
        KeyboardProbeLog.shared.write("kirinki window start \(KeyboardProbeLog.memory())")
    }

    nonisolated private static func afterWindow() {
        ParakeetLoadGuard(model: "keyboardKirinki", defaults: KeyboardBridge.sharedDefaults ?? .standard).end(loaded: true)
        trimIfTight()
        KeyboardProbeLog.shared.write("kirinki window end \(KeyboardProbeLog.memory())")
    }

    @available(iOS 26.0, *)
    func transcribe(_ url: URL, seconds: Double, turn: Turn?) async throws -> KeyboardParakeet.Transcript? {
        guard seconds > 0, let language = KeyboardSpeechModel.language else { return nil }
        let task: Task<String, Error>
        if let turn {
            task = turn.task
        } else {
            // A recovered recording, or the model finished loading during capture.
            guard !working, let recognizer else { return nil }
            task = Task {
                defer { prediction = nil }
                guardrail.begin()
                defer { guardrail.end(loaded: true) }
                return try await recognizer.recognize(url, check: Self.checkWindow)
            }
            prediction = task
        }
        let before = KeyboardParakeet.memory()
        let sampler = FootprintPeak()
        sampler.start()
        let start = Date()
        defer { log("finish", before, sampler.stop(), start) }
        let text: String
        do {
            text = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch KirinkiWindows.Failure.lowMemory {
            report("Memory ran low. Trying the entire recording with Apple Speech.")
            return nil
        } catch KirinkiWindows.Failure.unavailable {
            // The loader already recorded the reason.
            return nil
        } catch {
            if !warned && !Task.isCancelled {
                report("Kirinki couldn’t finish. Trying the entire recording with Apple Speech.")
            }
            return nil
        }
        try Task.checkCancellation()
        guard !warned else { return nil }
        // Every non-silent window must produce text or throw. An all-silent
        // recording needs neither an insertion nor a second recognizer.
        guard !text.isEmpty else { throw KeyboardSpeech.Failure.empty }
        if KeyboardSpeechModel.usesKirinki { report("Ready in keyboard.") }
        return .init(text: text, language: SpeechLanguage(locale: Locale(identifier: language), module: .speech),
                     engine: "Kirinki Global (keyboard)")
    }

    private func log(_ phase: String, _ before: KeyboardParakeet.Memory, _ peak: Int, _ start: Date) {
        KeyboardProbeLog.shared.write("kirinki \(phase) before=\(before.footprint) peak=\(peak) after=\(KeyboardParakeet.memory().footprint) available=\(before.available) seconds=\(Date().timeIntervalSince(start))")
    }
}

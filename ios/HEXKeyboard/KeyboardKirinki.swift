import Foundation

@MainActor
final class KeyboardKirinki {
    static let shared = KeyboardKirinki()
    private var recognizer: KirinkiRecognizer?
    private var loading: Task<Void, Never>?
    private var prediction: Task<String, Error>?
    private var warned = false
    private let guardrail = ParakeetLoadGuard(model: "keyboardKirinki", defaults: KeyboardBridge.sharedDefaults ?? .standard)

    private init() { guardrail.noteLaunch() }

    private func report(_ message: String) {
        KeyboardBridge.sharedDefaults?.set(message, forKey: KeyboardSpeechModel.statusKey)
    }

    func release(memoryWarning: Bool = false) {
        warned = warned || memoryWarning
        loading?.cancel()
        prediction?.cancel()
        recognizer = nil
        if memoryWarning && KeyboardSpeechModel.usesKirinki { report("Memory warning. Using Apple Speech.") }
    }

    var working: Bool { loading != nil || prediction != nil }

    nonisolated private static func permits(_ memory: KeyboardParakeet.Memory, loaded: Bool) -> Bool {
        var available = memory.available
        #if DEBUG && targetEnvironment(simulator)
        // Replay #2710's budget at admission only. Simulator does not enforce jetsam.
        if available == 0 { available = max(0, (77 << 20) - memory.footprint) }
        #endif
        return KirinkiStore.permits(available: available, loaded: loaded)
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
            return report("Unavailable. Using Apple Speech.")
        }
        guard !warned, !memoryWarned, !guardrail.lastLoadWasInterrupted else {
            release()
            return report("Load paused for safety. Using Apple Speech.")
        }
        guard recognizer == nil else { return report("Ready in keyboard.") }
        guard Self.permits(before, loaded: false) else {
            return report("Too little free memory. Using Apple Speech.")
        }
        report("Loading in keyboard. Using Apple Speech meanwhile.")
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
                    try KirinkiRecognizer(directory: KirinkiStore.directory)
                }.value
                guard !Task.isCancelled, KeyboardSpeechModel.usesKirinki else { return }
                recognizer = model
                report("Ready in keyboard.")
            } catch {
                report("Couldn’t load Kirinki. Using Apple Speech.")
            }
        }
    }

    func transcribe(_ url: URL, seconds: Double) async -> KeyboardParakeet.Transcript? {
        guard !working, let recognizer, let language = KeyboardSpeechModel.language else { return nil }
        let before = KeyboardParakeet.memory()
        guard seconds > 0, Self.permits(before, loaded: true) else {
            report("Too little free memory. Trying Apple Speech.")
            return nil
        }
        guardrail.begin()
        let start = Date()
        let sampler = FootprintPeak()
        sampler.start()
        defer {
            prediction = nil
            guardrail.end(loaded: true)
            log("predict", before, sampler.stop(), start)
        }
        let task = Task {
            try await recognizer.recognize(url) {
                let memory = KeyboardParakeet.memory()
                guard Self.permits(memory, loaded: true) else {
                    KeyboardProbeLog.shared.write("kirinki window rejected footprint=\(memory.footprint) available=\(memory.available)")
                    throw KirinkiWindows.Failure.lowMemory
                }
            }
        }
        prediction = task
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
        } catch {
            if !warned && !Task.isCancelled {
                report("Kirinki couldn’t finish. Trying the entire recording with Apple Speech.")
            }
            return nil
        }
        guard !text.isEmpty else { return nil }
        if !warned && KeyboardSpeechModel.usesKirinki { report("Ready in keyboard.") }
        return .init(text: text, language: SpeechLanguage(locale: Locale(identifier: language), module: .speech),
                     engine: "Kirinki Global (keyboard)")
    }

    private func log(_ phase: String, _ before: KeyboardParakeet.Memory, _ peak: Int, _ start: Date) {
        KeyboardProbeLog.shared.write("kirinki \(phase) before=\(before.footprint) peak=\(peak) after=\(KeyboardParakeet.memory().footprint) available=\(before.available) seconds=\(Date().timeIntervalSince(start))")
    }
}

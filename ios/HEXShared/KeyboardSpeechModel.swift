import Foundation
import Kirinki

/// Independent of the containing app's English / Multilingual choice.
nonisolated enum KeyboardSpeechModel: String {
    case automatic, kirinki

    static let key = "labs.keyboardSpeechModel"
    static let statusKey = "labs.keyboardSpeechModel.status"

    static func selected(in defaults: UserDefaults? = KeyboardBridge.sharedDefaults) -> Self {
        Self(rawValue: defaults?.string(forKey: key) ?? "") ?? .automatic
    }

    static var usesKirinki: Bool {
        selected() == .kirinki && KeyboardParakeetSettings().isEnabled
    }

    static var language: String? {
        guard !TwoLanguageDictationSettings().isEnabled,
              let wanted = LanguageSettings().wantedDictationLanguage(),
              let code = Locale(identifier: wanted).language.languageCode?.identifier,
              Core12Language(rawValue: code) != nil else { return nil }
        return wanted
    }
}

nonisolated enum KirinkiStore {
    static let digest = "badcb260076e723a58c4e72f22c154459ff66406c8f55ce33a70bf4373e16b75"
    static let bytes: Int64 = 135_108_008
    static let roots = ["CohereEncoder1.mlmodelc", "CohereEncoder2.mlmodelc", "CohereDecoderStep.mlmodelc",
                        "embed_lut3_recipe.json", "tokenizer.json"]
    static var directory: URL { SpeechModelStore.root.appendingPathComponent("kirinki-global-v1-badcb260") }

    static func installed(at url: URL = directory) -> Bool {
        (try? Data(contentsOf: url.appendingPathComponent(".complete"))) == Data(digest.utf8)
            && (roots + ["embed_lut3.bin"]).allSatisfy {
                FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path)
            }
    }

    // Keep these absolute reserves even when iOS doesn't report a useful limit.
    static func permits(available: Int, loaded: Bool) -> Bool {
        available >= (loaded ? 28 : 40) * 1_048_576
    }

    /// On a physical 77 MiB keyboard we saw warnings at 61.7 MiB and a window
    /// could transiently add 18.6 MiB. Leave one fifth of the reported limit
    /// free after a 19 MiB rise. This is a precaution, not an iOS guarantee.
    static func permitsWindow(footprint: Int, available: Int) -> Bool {
        permits(available: available, loaded: true)
            && available >= (footprint + available) / 5 + (19 << 20)
    }
}

/// The SDK has mutable caches. Confine construction and every prediction to one actor.
actor KirinkiRecognizer {
    private let model: KirinkiGlobalTranscriber

    init(directory: URL) throws {
        model = try KirinkiGlobalTranscriber(bundleURL: directory, profile: .keyboardResident5s)
    }

    func recognize(_ url: URL, check: @Sendable () throws -> Void = {}) throws -> String {
        try KirinkiWindows.transcribe(url, model: model, check: check)
    }

    func recognize(_ url: URL, progress: KirinkiWindows.Progress,
                   before: @Sendable () throws -> Void,
                   after: @Sendable () -> Void,
                   preview: @MainActor @Sendable (String) -> Void) async throws -> String {
        try await KirinkiWindows.stream(url, progress: progress, before: before, after: after, preview: preview) {
            try model.transcribe(samples: $0, language: nil, mode: .verbatim).text
        }
    }
}

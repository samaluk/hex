import Kirinki
import SwiftUI

nonisolated enum KirinkiInstaller {
    static func download() async throws {
        let root = SpeechModelStore.root
        try CohereNanoModelStore.prepareRoot(root)
        let partial = root.appendingPathComponent("kirinki-global-badcb260.zip.partial")
        let url = KirinkiModel.global.coreMLArchiveURL(revision: "89ee3f888432076d31830bc5373405cdd62b317a")
        try await CohereNanoInstaller.fetchArchive(url: url, bytes: KirinkiStore.bytes, to: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        try prepare(archive: partial, destination: KirinkiStore.directory, warm: true)
    }

    static func prepare(archive: URL, destination: URL, warm: Bool = false) throws {
        guard CleanupV3ModelStore.fileSize(of: archive) == KirinkiStore.bytes,
              try CleanupV3ModelStore.sha256(of: archive) == KirinkiStore.digest else {
            throw CohereNanoInstaller.InstallError.checksumMismatch
        }
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".kirinki-unpacking")
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try CleanupV3Archive.unpack(archive: archive, destination: staging, roots: KirinkiStore.roots,
                                    limits: .init(entries: 32, bytes: 160 << 20))
        _ = try KEBDEmbeddingBuilder.ensureReconstructed(bundleURL: staging)
        if warm {
            // Pay first-use specialization here. The extension still budgets for a cold cache.
            let model = try KirinkiGlobalTranscriber(bundleURL: staging, profile: .keyboardResident5s)
            _ = try model.transcribe(samples: [Float](repeating: 0, count: 16_000), mode: .verbatim)
        }
        try Data(KirinkiStore.digest.utf8).write(to: staging.appendingPathComponent(".complete"))
        guard KirinkiStore.installed(at: staging) else { throw CohereNanoInstaller.InstallError.invalidBundle }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: staging, to: destination)
    }
}

struct KirinkiModelRow: View {
    @AppStorage(KeyboardSpeechModel.key, store: KeyboardBridge.sharedDefaults) private var model = KeyboardSpeechModel.automatic
    @AppStorage(KeyboardSpeechModel.statusKey, store: KeyboardBridge.sharedDefaults) private var status = ""
    @State private var download = Download.shared

    @MainActor @Observable final class Download {
        static let shared = Download()
        var working = false
        var failed = false

        func start() {
            guard !working else { return }
            working = true
            failed = false
            Task {
                defer { working = false }
                do { try await KirinkiInstaller.download() }
                catch { failed = true }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Keyboard speech model")
                    .font(.body)
                    .foregroundStyle(HexTheme.textBase)
                Spacer()
                Picker("Keyboard speech model", selection: $model) {
                    Text("Default").tag(KeyboardSpeechModel.automatic)
                    Text("Kirinki Global").tag(KeyboardSpeechModel.kirinki)
                }
                .labelsHidden()
                .onChange(of: model) { status = "" }
            }
            if model == .kirinki {
                Text("Keyboard only. Detects 12 languages including Spanish and English. Processes long recordings in sections as you speak. If unavailable, tries installed Apple Speech for the whole recording.")
                if !KeyboardParakeetSettings().isEnabled {
                    Text("Turn on Speech model in keyboard in Dictation.")
                } else if KeyboardSpeechModel.language == nil {
                    Text("Unavailable for these language settings.")
                } else if download.working {
                    ProgressView("Downloading and verifying Kirinki…")
                } else if KirinkiStore.installed() {
                    Text(status.isEmpty ? "Installed. Open the keyboard to load." : status)
                } else {
                    if download.failed { Text("Couldn’t install Kirinki. Try again.") }
                    Button("Download Kirinki (135 MB, may use mobile data)") { download.start() }
                }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(HexTheme.textMuted)
        .padding(12)
    }
}

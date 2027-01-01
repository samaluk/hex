import AVFAudio
import Foundation
import Kirinki

/// The same cuts and reconciliation during capture and when replaying a finished file.
nonisolated enum KirinkiWindows {
    static let rate = 16_000
    static let window = 5 * rate

    enum Failure: Error {
        case invalidRecording, emptyWindow, lowMemory, unavailable
    }

    struct Cut: Equatable {
        let end: Int
        let advance: Int
    }

    /// Prefer a quiet interval near the end. With continuous speech, give
    /// the next decode a second of context and reconcile only that boundary.
    static func cut(_ samples: [Float], final: Bool) -> Cut {
        if final { return Cut(end: samples.count, advance: samples.count) }
        let frame = rate / 100
        var quiet = 0
        for end in stride(from: window, through: 3 * rate, by: -frame) {
            let energy = samples[(end - frame)..<end].reduce(Float.zero) { $0 + $1 * $1 }
            quiet = energy < Float(frame) * 0.003 * 0.003 ? quiet + 1 : 0
            if quiet == 12 {
                let midpoint = end + 5 * frame
                return Cut(end: midpoint, advance: midpoint)
            }
        }
        return Cut(end: window, advance: window - rate)
    }

    /// An artificial window end can turn a continuing clause into a sentence.
    /// Only repair a stop when the overlap agrees on the word and the next
    /// decode continues it in lower case. Leave other joins to the SDK.
    static func reconcile(_ text: String, _ next: String) -> String {
        let merged = OverlapStitcher.merge(accumulated: text, next: next)
        guard text.last == "." || text.last == "?",
              merged.hasPrefix(text + " "),
              let word = text.dropLast().split(separator: " ").last,
              word.count > 2, word.allSatisfy(\.isLetter),
              let tail = merged.dropFirst(text.count + 1).first, tail.isLowercase else {
            return merged
        }
        let suffix = merged.dropFirst(text.count)
        guard next.lowercased().hasSuffix((String(word) + suffix).lowercased()) else { return merged }
        return String(text.dropLast()) + suffix
    }

    /// The writer publishes the number of committed frames, never PCM. If recognition
    /// stalls, only the newest count matters. The existing temporary WAV is the backlog.
    final class Progress: Sendable {
        struct Update: Sendable {
            let frames: Int64
            let final: Bool
        }

        private let channel = AsyncStream<Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var updates: AsyncStream<Update> { channel.stream }

        func wrote(_ frames: Int64) {
            guard frames > window else { return }
            channel.continuation.yield(Update(frames: frames, final: false))
        }

        func finish(_ frames: Int64) {
            channel.continuation.yield(Update(frames: frames, final: true))
            channel.continuation.finish()
        }

        func cancel() { channel.continuation.finish() }
    }

    struct Cursor {
        private(set) var position: Int64 = 0
        private(set) var text = ""
        private var overlap = false

        // Wait for one frame past the window. An exact five-second last window must
        // use the final cut even if the writer has not flushed the WAV header yet.
        func count(through frames: Int64, final: Bool) -> Int {
            let available = frames - position
            guard available > 0, final || available > window else { return 0 }
            return min(window, Int(available))
        }

        mutating func consume(_ samples: [Float], final: Bool,
                              decode: ([Float]) throws -> String) throws {
            let split = cut(samples, final: final)
            let chunk = samples.prefix(split.end)
            if !CohereNanoFrontend.isSilent(chunk) {
                let next = try decode(chunk.count == samples.count ? samples : Array(chunk))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                guard !next.isEmpty else { throw Failure.emptyWindow }
                if overlap {
                    text = reconcile(text, next)
                } else {
                    if !text.isEmpty && !OverlapStitcher.isCJKText(next) { text += " " }
                    text += next
                }
            }
            position += Int64(split.advance)
            overlap = split.advance < split.end
        }
    }

    /// Only for KeyboardPCMFile. Its fixed header is patched at close, so a normal
    /// AVAudioFile reader would see zero frames while the capture is in progress.
    static func readPCM(_ file: FileHandle, at position: Int64, count: Int) throws -> [Float] {
        try file.seek(toOffset: UInt64(KeyboardPCMFile.wavHeaderBytes) + UInt64(position) * 2)
        guard let data = try file.read(upToCount: count * 2), data.count == count * 2 else {
            throw Failure.invalidRecording
        }
        return data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32768 }
        }
    }

    /// File reads and decoding stay on the recognizer's actor. An admission failure
    /// during capture leaves the cursor in place. Try again a second of audio later,
    /// or immediately at Stop, when the recording UI and audio session can let go.
    static func stream(
        _ url: URL, progress: Progress,
        isolation: isolated (any Actor)? = #isolation,
        before: () throws -> Void, after: () -> Void,
        preview: @MainActor @Sendable (String) -> Void,
        decode: ([Float]) throws -> String
    ) async throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var cursor = Cursor()
        var retryAt: Int64 = 0
        for await update in progress.updates {
            guard update.final || update.frames >= retryAt else { continue }
            while true {
                try Task.checkCancellation()
                let count = cursor.count(through: update.frames, final: update.final)
                guard count > 0 else { break }
                let final = update.final && cursor.position + Int64(count) == update.frames
                var predicting = false
                do {
                    defer { if predicting { after() } }
                    try autoreleasepool {
                        let samples = try readPCM(file, at: cursor.position, count: count)
                        try cursor.consume(samples, final: final) { chunk in
                            try before()
                            predicting = true
                            return try decode(chunk)
                        }
                    }
                } catch Failure.lowMemory where !update.final && !predicting {
                    retryAt = update.frames + Int64(rate)
                    break
                }
                if !update.final, predicting { await preview(cursor.text) }
            }
            if update.final {
                try Task.checkCancellation()
                guard cursor.position == update.frames else { throw Failure.invalidRecording }
                return cursor.text
            }
        }
        // An abandoned writer must never turn its prefix into a result.
        throw CancellationError()
    }

    static func transcribe(_ url: URL, model: KirinkiGlobalTranscriber,
                           check: () throws -> Void) throws -> String {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == Double(rate), format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(window)),
              let channel = buffer.floatChannelData?[0] else { throw Failure.invalidRecording }

        var cursor = Cursor()
        let length = file.length
        while cursor.position < length {
            try Task.checkCancellation()
            try autoreleasepool {
                let count = cursor.count(through: length, final: true)
                file.framePosition = cursor.position
                try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
                guard buffer.frameLength == count else { throw Failure.invalidRecording }
                let samples = Array(UnsafeBufferPointer(start: channel, count: count))
                let final = cursor.position + Int64(count) == length
                try cursor.consume(samples, final: final) { chunk in
                    try check()
                    return try model.transcribe(samples: chunk, language: nil, mode: .verbatim).text
                }
            }
        }
        return cursor.text
    }
}

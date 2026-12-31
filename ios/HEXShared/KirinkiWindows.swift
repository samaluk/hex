import AVFAudio
import Foundation
import Kirinki

/// Read the keyboard's finalized mono PCM file in bounded windows. Only the
/// transcript grows with the turn. Never return a partial result after a failure.
nonisolated enum KirinkiWindows {
    static let rate = 16_000
    static let window = 5 * rate

    enum Failure: Error {
        case invalidRecording, emptyWindow, lowMemory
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

    static func transcribe(_ url: URL, model: KirinkiGlobalTranscriber,
                           check: () throws -> Void) throws -> String {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == Double(rate), format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(window)),
              let channel = buffer.floatChannelData?[0] else { throw Failure.invalidRecording }

        var text = ""
        var overlap = false
        var position: AVAudioFramePosition = 0
        let length = file.length
        while position < length {
            try Task.checkCancellation()
            try autoreleasepool {
                let count = min(window, Int(length - position))
                file.framePosition = position
                try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
                guard buffer.frameLength == count else { throw Failure.invalidRecording }
                var samples = Array(UnsafeBufferPointer(start: channel, count: count))
                let split = cut(samples, final: position + Int64(count) == length)
                samples.removeLast(count - split.end)
                position += Int64(split.advance)
                defer { overlap = split.advance < split.end }
                guard !CohereNanoFrontend.isSilent(samples[...]) else { return }
                try check()
                let next = try model.transcribe(samples: samples, language: nil, mode: .verbatim)
                    .text.trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                guard !next.isEmpty else { throw Failure.emptyWindow }
                if overlap {
                    text = reconcile(text, next)
                } else {
                    if !text.isEmpty && !OverlapStitcher.isCJKText(next) { text += " " }
                    text += next
                }
            }
        }
        return text
    }
}

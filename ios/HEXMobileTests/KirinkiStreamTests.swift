import XCTest
@testable import HEX

final class KirinkiStreamTests: XCTestCase {
    private func recording(seconds: Int = 9, rate: Int = 16_000) throws -> KeyboardPCMFile {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = try KeyboardPCMFile(url: url, inputSampleRate: Double(rate))
        let block = Data(repeating: 0x20, count: rate / 5)
        for _ in 0..<(seconds * 10) { file.append(block) }
        return file
    }

    func testCoalescingKeepsTheFinalCountAndLastExactWindow() async throws {
        let file = try recording()
        let progress = KirinkiWindows.Progress()
        for i in 1...144 { progress.wrote(Int64(i * 1000)) }
        progress.finish(try file.finish())
        var sizes = [Int]()
        let text = try await KirinkiWindows.stream(file.url, progress: progress, before: {}, after: {},
                                                  preview: { _ in XCTFail("No interim update after Stop") }) { samples in
            sizes.append(samples.count)
            return sizes.count == 1 ? "We finally found." : "finally found the bridge."
        }
        XCTAssertEqual(sizes, [80_000, 80_000])
        XCTAssertEqual(text, "We finally found the bridge.")
    }

    func testGrowingFileAndResamplerTail() async throws {
        for rate in [16_000, 48_000] {
            let file = try recording(seconds: 5, rate: rate)
            let progress = KirinkiWindows.Progress()
            file.append(Data(repeating: 0x20, count: rate / 2)) { progress.wrote($0) }
            var sizes = [Int]()
            let text = try await KirinkiWindows.stream(file.url, progress: progress, before: {}, after: {},
                                                      preview: { XCTAssertEqual($0, "Hola, Daniel.") }) { samples in
                sizes.append(samples.count)
                if sizes.count == 1 {
                    progress.finish(try file.finish())
                    return "Hola, Daniel."
                }
                return "Daniel. Let's go."
            }
            XCTAssertEqual(text, "Hola, Daniel. Let's go.")
            XCTAssertEqual(sizes.first, 80_000)
            XCTAssertEqual(sizes.last, Int(try file.finish()) - 64_000)
        }
    }

    func testTemporaryPressureDefersTheSameWindowUntilStop() async throws {
        let file = try recording(seconds: 6)
        let frames = try file.finish()
        let progress = KirinkiWindows.Progress()
        progress.wrote(frames)
        var attempts = 0
        var completed = 0
        let text = try await KirinkiWindows.stream(file.url, progress: progress, before: {
            attempts += 1
            if attempts == 1 {
                progress.finish(frames)
                throw KirinkiWindows.Failure.lowMemory
            }
        }, after: { completed += 1 }, preview: { _ in XCTFail("No premature words") }) { samples in
            samples.count == KirinkiWindows.window ? "One two three" : "two three four."
        }
        XCTAssertEqual(text, "One two three four.")
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(completed, 2)
    }

    func testSilenceSkipsPredictionAndPreview() async throws {
        let file = try recording(seconds: 0)
        let progress = KirinkiWindows.Progress()
        file.append(Data(count: 8 * 16_000 * 2)) { progress.wrote($0) }
        progress.finish(try file.finish())
        let text = try await KirinkiWindows.stream(file.url, progress: progress, before: {
            XCTFail("Silence does not need model admission")
        }, after: {}, preview: { _ in XCTFail("No words to preview") }) { _ in
            XCTFail("Silence does not need inference")
            return "Unexpected words"
        }
        XCTAssertTrue(text.isEmpty)
    }

    func testAbandonmentFailureAndTruncationNeverReturnAPrefix() async throws {
        let file = try recording(seconds: 6)
        let frames = try file.finish()
        for fault in ["cancel", "short read", "empty", "no memory"] {
            let progress = KirinkiWindows.Progress()
            progress.wrote(frames)
            var calls = 0
            do {
                _ = try await KirinkiWindows.stream(file.url, progress: progress, before: {
                    if calls == 1 && fault == "no memory" { throw KirinkiWindows.Failure.lowMemory }
                }, after: {}, preview: { _ in }) { _ in
                    calls += 1
                    if calls == 1 {
                        if fault == "cancel" { progress.cancel() }
                        else { progress.finish(frames + (fault == "short read" ? 1 : 0)) }
                        return "Just the beginning"
                    }
                    return ""
                }
                XCTFail("Returned partial text after \(fault)")
            } catch is CancellationError {
                XCTAssertEqual(fault, "cancel")
            } catch KirinkiWindows.Failure.invalidRecording {
                XCTAssertEqual(fault, "short read")
            } catch KirinkiWindows.Failure.emptyWindow {
                XCTAssertEqual(fault, "empty")
            } catch KirinkiWindows.Failure.lowMemory {
                XCTAssertEqual(fault, "no memory")
            }
        }
    }
}

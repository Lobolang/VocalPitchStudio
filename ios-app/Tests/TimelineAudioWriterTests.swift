import AVFoundation
import XCTest
@testable import VocalPitchStudio

final class TimelineAudioWriterTests: XCTestCase {

    private func makeSine(freq: Double, durationSec: Double, sampleRate: Double, amp: Float = 0.5) -> [Float] {
        let count = Int((durationSec * sampleRate).rounded())
        return (0..<count).map { i in
            amp * Float(sin(2.0 * .pi * freq * Double(i) / sampleRate))
        }
    }

    private func readWavInt16Samples(from url: URL) throws -> (sampleRate: Int, samples: [Int16]) {
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThanOrEqual(data.count, 44)
        let sr = UInt32(data[24])
            | (UInt32(data[25]) << 8)
            | (UInt32(data[26]) << 16)
            | (UInt32(data[27]) << 24)
        let pcmByteCount = data.count - 44
        let sampleCount = pcmByteCount / 2
        var samples = [Int16](repeating: 0, count: sampleCount)
        samples.withUnsafeMutableBytes { dst in
            _ = data.copyBytes(to: dst.bindMemory(to: UInt8.self), from: 44..<(44 + sampleCount * 2))
        }
        return (Int(sr), samples)
    }

    func testForwardSeekZeroFillsAndAlignsPostSeekTone() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_seek_fwd_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let sr = 44_100.0
        let writer = TimelineWavAudioWriter(url: url, targetSampleRate: sr)
        // 0..1s: 440Hz tone
        writer.writeMonoSamples(makeSine(freq: 440.0, durationSec: 1.0, sampleRate: sr), inputSampleRate: sr)
        // Simulate tapping +10s: jump from 1.0s to 11.0s
        writer.seekOrZeroFill(toSample: Int64(11.0 * sr))
        // 11..12s: 880Hz tone
        writer.writeMonoSamples(makeSine(freq: 880.0, durationSec: 1.0, sampleRate: sr), inputSampleRate: sr)
        writer.close()

        let (readSr, pcm) = try readWavInt16Samples(from: url)
        XCTAssertEqual(readSr, 44_100)
        XCTAssertEqual(pcm.count, Int(12.0 * sr))

        // Verify 0.2..0.8s has energy
        let firstPeak = pcm[Int(0.2 * sr)..<Int(0.8 * sr)].map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(firstPeak, 10_000)

        // Verify skipped 1.0..11.0s gap is pure silence
        let gapPeak = pcm[Int(1.0 * sr)..<Int(11.0 * sr)].map { abs(Int($0)) }.max() ?? -1
        XCTAssertEqual(gapPeak, 0)

        // Verify 11.2..11.8s has aligned post-seek energy
        let postPeak = pcm[Int(11.2 * sr)..<Int(11.8 * sr)].map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(postPeak, 10_000)
    }

    func testBackwardSeekTruncatesOldTailAndOverwritesCleanly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_seek_bwd_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let sr = 44_100.0
        let writer = TimelineWavAudioWriter(url: url, targetSampleRate: sr)
        // Write 3.0s at amplitude 0.2
        writer.writeMonoSamples(makeSine(freq: 300.0, durationSec: 3.0, sampleRate: sr, amp: 0.2), inputSampleRate: sr)
        // Rewind to 1.0s and truncate old 1.0..3.0s audio
        writer.truncate(toSample: Int64(1.0 * sr))
        // Re-sing 0.5s at higher amplitude 0.8
        writer.writeMonoSamples(makeSine(freq: 600.0, durationSec: 0.5, sampleRate: sr, amp: 0.8), inputSampleRate: sr)
        writer.close()

        let (_, pcm) = try readWavInt16Samples(from: url)
        XCTAssertEqual(pcm.count, Int(1.5 * sr), "Truncated tail after backward seek should not linger")

        let beforePeak = pcm[Int(0.1 * sr)..<Int(0.9 * sr)].map { abs(Int($0)) }.max() ?? 0
        let afterPeak = pcm[Int(1.1 * sr)..<Int(1.4 * sr)].map { abs(Int($0)) }.max() ?? 0
        XCTAssertLessThan(beforePeak, 8_000)
        XCTAssertGreaterThan(afterPeak, 20_000)
    }

    func testResamplingAcross48kHzAnd16kHzPreservesExactDuration() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_resample_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = TimelineWavAudioWriter(url: url, targetSampleRate: 44_100.0)
        // 1.0s at 48kHz in 1024-frame buffers (simulating iPhone built-in mic)
        let tone48 = makeSine(freq: 440.0, durationSec: 1.0, sampleRate: 48_000.0)
        var offset = 0
        while offset < tone48.count {
            let end = min(tone48.count, offset + 1024)
            writer.writeMonoSamples(Array(tone48[offset..<end]), inputSampleRate: 48_000.0)
            offset = end
        }
        // Switch mid-take to 16kHz (simulating Bluetooth HFP headset connect) for 1.0s
        let tone16 = makeSine(freq: 440.0, durationSec: 1.0, sampleRate: 16_000.0)
        offset = 0
        while offset < tone16.count {
            let end = min(tone16.count, offset + 512)
            writer.writeMonoSamples(Array(tone16[offset..<end]), inputSampleRate: 16_000.0)
            offset = end
        }
        writer.close()

        let (_, pcm) = try readWavInt16Samples(from: url)
        let expected = 88_200 // 2.0s @ 44.1kHz
        XCTAssertLessThanOrEqual(abs(pcm.count - expected), 4, "Resampled sample count should stay locked within <0.1ms")
    }

    func testTranscodeWavToM4APreservesTimelineDuration() throws {
        let wavURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_x_in_\(UUID().uuidString).wav")
        let m4aURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_x_out_\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: wavURL)
            try? FileManager.default.removeItem(at: m4aURL)
        }

        let sr = 44_100.0
        let writer = TimelineWavAudioWriter(url: wavURL, targetSampleRate: sr)
        writer.writeMonoSamples(makeSine(freq: 440.0, durationSec: 0.5, sampleRate: sr), inputSampleRate: sr)
        writer.seekOrZeroFill(toSample: Int64(4.5 * sr))
        writer.writeMonoSamples(makeSine(freq: 523.25, durationSec: 0.5, sampleRate: sr), inputSampleRate: sr)
        writer.close()

        try SongLibraryStore.transcodeWavToM4A(sourceURL: wavURL, destinationURL: m4aURL)
        let outFile = try AVAudioFile(forReading: m4aURL)
        let outDuration = Double(outFile.length) / outFile.processingFormat.sampleRate
        XCTAssertEqual(outDuration, 5.0, accuracy: 0.12)
    }
}

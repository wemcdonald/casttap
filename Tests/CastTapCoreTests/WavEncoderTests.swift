import Foundation
import Testing
@testable import CastTapCore

@Suite("AudioEncoder WAV Tests")
struct WavEncoderTests {
    @Test func streamingWavHeaderStructure() {
        let header = AudioEncoder.makeStreamingWavHeader(sampleRate: 48000, channels: 2, bitsPerSample: 16)
        #expect(header.count == 44)
        #expect(String(data: header[0..<4], encoding: .ascii) == "RIFF")
        #expect(String(data: header[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: header[12..<16], encoding: .ascii) == "fmt ")
        #expect(String(data: header[36..<40], encoding: .ascii) == "data")

        let channels = header.subdata(in: 22..<24).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }
        let sampleRate = header.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let bits = header.subdata(in: 34..<36).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }
        #expect(channels == 2)
        #expect(sampleRate == 48000)
        #expect(bits == 16)
    }

    @Test func float32ToInt16ConversionAndClamping() {
        let samples: [Float32] = [0.0, 1.0, -1.0, 2.5, -3.0, 0.5]
        let floatData = samples.withUnsafeBytes { Data($0) }
        let pcm = AudioEncoder.convertFloat32ToInt16LE(floatData)
        #expect(pcm.count == samples.count * 2)

        let out = pcm.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Int16.self)).map { Int16(littleEndian: $0) }
        }
        #expect(out[0] == 0)
        #expect(out[1] == 32767)
        #expect(out[2] == -32767)
        #expect(out[3] == 32767)
        #expect(out[4] == -32767)
        #expect(out[5] == 16383)
    }

    @Test func ffmpegEncodersEmitBytesForLivePCM() async throws {
        guard AudioEncoder.findFFmpeg() != nil else { return }

        // 0.25s of stereo 48kHz 440Hz sine wave Float32 PCM
        let frameCount = 12000
        var floats = [Float32](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let v = Float32(sin(2.0 * Double.pi * 440.0 * Double(i) / 48000.0) * 0.4)
            floats[i * 2] = v
            floats[i * 2 + 1] = v
        }
        let pcm = floats.withUnsafeBytes { Data($0) }

        for format in [AudioStreamFormat.mp3_320, .aac_256, .flac] {
            let enc = AudioEncoder(format: format)
            var totalBytes = 0
            let lock = NSLock()
            enc.onEncodedData = { data in
                lock.lock()
                totalBytes += data.count
                lock.unlock()
            }
            enc.start()
            enc.pushFloat32PCM(pcm)
            enc.pushFloat32PCM(pcm)
            try await Task.sleep(nanoseconds: 350_000_000)
            enc.stop()

            let emitted = lock.withLock { totalBytes }
            #expect(emitted > 0, "Expected non-empty encoded stream for \(format.rawValue)")
        }
    }
}

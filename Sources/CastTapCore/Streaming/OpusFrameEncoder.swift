import Foundation
import Darwin
import COpusShim

/// Real-time 48 kHz stereo Opus frame encoder backed by dynamically loaded `libopus`.
/// Accumulates arbitrary CoreAudio Float32 stereo PCM callbacks into exact 10 ms (480-sample)
/// Opus frames for low-latency Google Cast Streaming (UDP/RTP).
public final class OpusFrameEncoder {
    public static let sampleRate: Int32 = 48_000
    public static let channels: Int32 = 2
    public static let frameDurationMs: Int = 10
    public static let samplesPerChannelPerFrame: Int32 = 480 // 10 ms at 48 kHz
    public static let bytesPerPCMFrame: Int = Int(samplesPerChannelPerFrame) * Int(channels) * MemoryLayout<Float32>.size // 3840 bytes

    // libopus constants (from opus_defines.h)
    private static let opusApplicationAudio: Int32 = 2049
    private static let opusSetBitrateRequest: Int32 = 4002
    private static let opusSetVBRRequest: Int32 = 4006
    private static let opusSetComplexityRequest: Int32 = 4010
    private static let opusSetInbandFECRequest: Int32 = 4012
    private static let opusSetDTXRequest: Int32 = 4016

    public let bitrate: Int32
    /// Emits `(opusPayload, rtpTimestampDelta)` for each encoded 10 ms frame.
    public var onOpusFrame: ((Data, UInt32) -> Void)?

    private struct LibOpusAPI {
        typealias CreateFn = @convention(c) (Int32, Int32, Int32, UnsafeMutablePointer<Int32>?) -> UnsafeMutableRawPointer?
        typealias EncodeFloatFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<Float>?, Int32, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
        typealias DestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

        let handle: UnsafeMutableRawPointer
        let create: CreateFn
        let encodeFloat: EncodeFloatFn
        let destroy: DestroyFn
        let ctlSymbol: UnsafeMutableRawPointer
    }

    private static let loadedLibrary: LibOpusAPI? = {
        var candidates: [String] = []
        if let execURL = Bundle.main.executableURL {
            let frameworksDir = execURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Frameworks", isDirectory: true)
            candidates.append(frameworksDir.appendingPathComponent("libopus.0.dylib").path)
            candidates.append(frameworksDir.appendingPathComponent("libopus.dylib").path)
        }
        candidates += [
            "/opt/homebrew/lib/libopus.0.dylib",
            "/opt/homebrew/lib/libopus.dylib",
            "/usr/local/lib/libopus.0.dylib",
            "/usr/local/lib/libopus.dylib",
            "libopus.0.dylib",
            "libopus.dylib"
        ]

        for path in candidates {
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { continue }
            guard let symCreate = dlsym(handle, "opus_encoder_create"),
                  let symEncode = dlsym(handle, "opus_encode_float"),
                  let symDestroy = dlsym(handle, "opus_encoder_destroy"),
                  let symCtl = dlsym(handle, "opus_encoder_ctl") else {
                dlclose(handle)
                continue
            }
            return LibOpusAPI(
                handle: handle,
                create: unsafeBitCast(symCreate, to: LibOpusAPI.CreateFn.self),
                encodeFloat: unsafeBitCast(symEncode, to: LibOpusAPI.EncodeFloatFn.self),
                destroy: unsafeBitCast(symDestroy, to: LibOpusAPI.DestroyFn.self),
                ctlSymbol: symCtl
            )
        }
        return nil
    }()

    public static var isAvailable: Bool {
        loadedLibrary != nil
    }

    private let lock = NSLock()
    private var encoderPtr: UnsafeMutableRawPointer?
    private var pcmAccumulator = Data()
    private var outputBuffer = [UInt8](repeating: 0, count: 4000)

    public init?(bitrate: Int32 = 256_000) {
        guard let api = Self.loadedLibrary else { return nil }
        self.bitrate = bitrate

        var err: Int32 = 0
        guard let ptr = api.create(Self.sampleRate, Self.channels, Self.opusApplicationAudio, &err),
              err == 0 else {
            return nil
        }

        // Configure encoder via ABI-safe C variadic wrapper
        _ = cb_opus_encoder_ctl_int(api.ctlSymbol, ptr, Self.opusSetBitrateRequest, bitrate)
        _ = cb_opus_encoder_ctl_int(api.ctlSymbol, ptr, Self.opusSetVBRRequest, 1)
        _ = cb_opus_encoder_ctl_int(api.ctlSymbol, ptr, Self.opusSetComplexityRequest, 6)
        _ = cb_opus_encoder_ctl_int(api.ctlSymbol, ptr, Self.opusSetInbandFECRequest, 0)
        _ = cb_opus_encoder_ctl_int(api.ctlSymbol, ptr, Self.opusSetDTXRequest, 0)

        self.encoderPtr = ptr
        self.pcmAccumulator.reserveCapacity(Self.bytesPerPCMFrame * 4)
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let ptr = encoderPtr, let api = Self.loadedLibrary {
            api.destroy(ptr)
            encoderPtr = nil
        }
        pcmAccumulator.removeAll(keepingCapacity: false)
    }

    public func resetBuffer() {
        lock.lock()
        pcmAccumulator.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Push interleaved stereo Float32 PCM (48 kHz). Encodes and emits every complete 10 ms frame.
    public func pushFloat32PCM(_ pcmData: Data) {
        guard !pcmData.isEmpty else { return }

        var framesToEmit: [Data] = []

        lock.lock()
        guard let ptr = encoderPtr, let api = Self.loadedLibrary else {
            lock.unlock()
            return
        }

        pcmAccumulator.append(pcmData)
        let frameBytes = Self.bytesPerPCMFrame

        var consumedOffset = 0
        while pcmAccumulator.count - consumedOffset >= frameBytes {
            let sliceStart = pcmAccumulator.startIndex + consumedOffset
            let sliceEnd = sliceStart + frameBytes
            let encoded = encodeOneFrameLocked(
                api: api,
                encoder: ptr,
                pcmSlice: pcmAccumulator[sliceStart..<sliceEnd]
            )
            if let encoded {
                framesToEmit.append(encoded)
            }
            consumedOffset += frameBytes
        }

        if consumedOffset > 0 {
            pcmAccumulator.removeFirst(consumedOffset)
        }
        lock.unlock()

        let delta = UInt32(Self.samplesPerChannelPerFrame)
        for frame in framesToEmit {
            onOpusFrame?(frame, delta)
        }
    }

    /// Encodes a single 10 ms frame of digital silence (useful for stream priming or testing).
    public func encodeSilenceFrame() -> Data? {
        let silence = Data(count: Self.bytesPerPCMFrame)
        lock.lock()
        defer { lock.unlock() }
        guard let ptr = encoderPtr, let api = Self.loadedLibrary else { return nil }
        return encodeOneFrameLocked(api: api, encoder: ptr, pcmSlice: silence[silence.startIndex..<silence.endIndex])
    }

    private func encodeOneFrameLocked(
        api: LibOpusAPI,
        encoder: UnsafeMutableRawPointer,
        pcmSlice: Data.SubSequence
    ) -> Data? {
        // Copy to aligned Float array to guarantee 4-byte alignment
        let sampleCount = Int(Self.samplesPerChannelPerFrame) * Int(Self.channels)
        var floats = [Float](repeating: 0, count: sampleCount)
        _ = floats.withUnsafeMutableBytes { dst in
            pcmSlice.copyBytes(to: dst)
        }

        let maxBytes = Int32(outputBuffer.count)
        let encodedLen: Int32 = floats.withUnsafeBufferPointer { pcmPtr in
            outputBuffer.withUnsafeMutableBufferPointer { outPtr in
                api.encodeFloat(
                    encoder,
                    pcmPtr.baseAddress,
                    Self.samplesPerChannelPerFrame,
                    outPtr.baseAddress,
                    maxBytes
                )
            }
        }

        guard encodedLen > 0 else { return nil }
        return Data(bytes: outputBuffer, count: Int(encodedLen))
    }
}

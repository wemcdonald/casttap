import Foundation

public final class AudioEncoder {
    public let requestedFormat: AudioStreamFormat
    public let effectiveFormat: AudioStreamFormat
    public let sampleRate: Int = 48000
    public let channels: Int = 2

    public var onEncodedData: ((Data) -> Void)?

    private let ffmpegPath: String?
    private let workQueue = DispatchQueue(label: "com.casttap.encoder", qos: .userInitiated)
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var isRunning = false
    private let lock = NSLock()
    private var cachedHeader: Data = Data()

    public init(format: AudioStreamFormat) {
        self.requestedFormat = format
        let foundFFmpeg = Self.findFFmpeg()
        self.ffmpegPath = foundFFmpeg
        if format.requiresFFmpeg && foundFFmpeg == nil {
            self.effectiveFormat = .wav
        } else {
            self.effectiveFormat = format
        }
    }

    deinit {
        stop()
    }

    public static func findFFmpeg() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/opt/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ]
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let full = String(dir) + "/ffmpeg"
                if FileManager.default.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return nil
    }

    /// Returns any container header bytes that must precede live audio chunks for newly connected HTTP clients.
    public func streamHeaderData() -> Data {
        if effectiveFormat == .wav {
            return Self.makeStreamingWavHeader(sampleRate: sampleRate, channels: channels, bitsPerSample: 16)
        }
        lock.lock()
        let hdr = cachedHeader
        lock.unlock()
        return hdr
    }

    public func start() {
        workQueue.sync {
            guard !isRunning else { return }
            isRunning = true
            lock.lock()
            cachedHeader = Data()
            lock.unlock()

            if effectiveFormat == .wav {
                return
            }
            startFFmpegProcess()
        }
    }

    public func stop() {
        workQueue.sync {
            guard isRunning else { return }
            isRunning = false

            stdoutHandle?.readabilityHandler = nil
            try? stdinHandle?.close()
            try? stdoutHandle?.close()
            stdinHandle = nil
            stdoutHandle = nil

            if let proc = process {
                if proc.isRunning {
                    proc.terminate()
                }
                process = nil
            }
        }
    }

    /// Accepts interleaved stereo Float32 PCM frames from CoreAudio capture.
    public func pushFloat32PCM(_ data: Data) {
        if effectiveFormat == .wav {
            let pcm16 = Self.convertFloat32ToInt16LE(data)
            onEncodedData?(pcm16)
            return
        }

        workQueue.async { [weak self] in
            guard let self, self.isRunning, let stdin = self.stdinHandle else { return }
            do {
                try stdin.write(contentsOf: data)
            } catch {
                // Pipe closed (process exiting)
            }
        }
    }

    // MARK: - Native WAV Helpers

    public static func makeStreamingWavHeader(sampleRate: Int, channels: Int, bitsPerSample: Int) -> Data {
        let byteRate = UInt32(sampleRate * channels * (bitsPerSample / 8))
        let blockAlign = UInt16(channels * (bitsPerSample / 8))
        // Use 0x7FFFFFFF (2 GiB, ~3.1 hours at 48kHz stereo) for live streaming compatibility
        let dataChunkSize: UInt32 = 0x7FFF_FF00
        let riffChunkSize: UInt32 = dataChunkSize + 36

        var header = Data(capacity: 44)
        header.append(contentsOf: "RIFF".utf8)
        appendLE(riffChunkSize, to: &header)
        header.append(contentsOf: "WAVE".utf8)

        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &header)                 // Subchunk1Size (PCM)
        appendLE(UInt16(1), to: &header)                  // AudioFormat = 1 (PCM)
        appendLE(UInt16(channels), to: &header)           // NumChannels
        appendLE(UInt32(sampleRate), to: &header)         // SampleRate
        appendLE(byteRate, to: &header)                   // ByteRate
        appendLE(blockAlign, to: &header)                 // BlockAlign
        appendLE(UInt16(bitsPerSample), to: &header)      // BitsPerSample

        header.append(contentsOf: "data".utf8)
        appendLE(dataChunkSize, to: &header)
        return header
    }

    public static func convertFloat32ToInt16LE(_ floatData: Data) -> Data {
        let sampleCount = floatData.count / MemoryLayout<Float32>.size
        var out = Data(count: sampleCount * MemoryLayout<Int16>.size)
        floatData.withUnsafeBytes { srcRaw in
            let src = srcRaw.bindMemory(to: Float32.self)
            out.withUnsafeMutableBytes { dstRaw in
                let dst = dstRaw.bindMemory(to: Int16.self)
                for i in 0..<sampleCount {
                    let clamped = max(-1.0, min(1.0, src[i]))
                    let scaled = clamped * 32767.0
                    dst[i] = Int16(scaled).littleEndian
                }
            }
        }
        return out
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    // MARK: - FFmpeg Subprocess

    private func startFFmpegProcess() {
        guard let path = ffmpegPath else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)

        var args: [String] = [
            "-hide_banner",
            "-loglevel", "error",
            "-probesize", "32",
            "-analyzeduration", "0",
            "-fflags", "nobuffer",
            "-flags", "low_delay",
            "-f", "f32le",
            "-ar", "\(sampleRate)",
            "-ac", "\(channels)",
            "-i", "pipe:0",
            "-max_delay", "0",
            "-flush_packets", "1"
        ]

        switch effectiveFormat {
        case .mp3_320:
            args += ["-c:a", "libmp3lame", "-b:a", "320k", "-write_xing", "0", "-f", "mp3", "pipe:1"]
        case .mp3_192:
            args += ["-c:a", "libmp3lame", "-b:a", "192k", "-write_xing", "0", "-f", "mp3", "pipe:1"]
        case .flac:
            args += ["-c:a", "flac", "-compression_level", "3", "-f", "flac", "pipe:1"]
        case .aac_256:
            args += ["-c:a", "aac", "-b:a", "256k", "-f", "adts", "pipe:1"]
        case .wav:
            return
        }

        proc.arguments = args

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Prevent SIGPIPE from terminating the app if ffmpeg exits early
        signal(SIGPIPE, SIG_IGN)

        let format = effectiveFormat
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self, !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if format == .flac {
                self.lock.lock()
                if self.cachedHeader.isEmpty && chunk.starts(with: Data("fLaC".utf8)) {
                    // Cache FLAC stream header block (fLaC + STREAMINFO = 42 bytes minimum)
                    if let headerSlice = Self.extractFlacHeader(from: chunk) {
                        self.cachedHeader = headerSlice
                    }
                }
                self.lock.unlock()
            }
            self.onEncodedData?(chunk)
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinHandle = inPipe.fileHandleForWriting
            self.stdoutHandle = outPipe.fileHandleForReading
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
        }
    }

    private static func extractFlacHeader(from data: Data) -> Data? {
        guard data.count >= 8, data.starts(with: Data("fLaC".utf8)) else { return nil }
        var offset = 4
        while offset + 4 <= data.count {
            let headerByte = data[offset]
            let isLast = (headerByte & 0x80) != 0
            let length = (Int(data[offset + 1]) << 16) | (Int(data[offset + 2]) << 8) | Int(data[offset + 3])
            offset += 4 + length
            if offset > data.count {
                return nil
            }
            if isLast {
                return data.subdata(in: 0..<offset)
            }
        }
        return nil
    }
}

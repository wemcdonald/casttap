import Foundation
import CoreAudio

public final class VirtualDeviceCapture {
    public var onAudioPCM: ((Data) -> Void)?
    public var onAudioLevel: ((Float, Bool) -> Void)?

    private var deviceID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private let deliveryQueue = DispatchQueue(label: "com.casttap.capture.delivery", qos: .userInteractive)
    private let stateLock = NSLock()
    private var isRunning = false
    private var levelFrameAccumulator: Int = 0

    public init() {}

    deinit {
        stop()
    }

    public func start(captureDeviceID: AudioDeviceID) -> Bool {
        stop()
        stateLock.lock()
        defer { stateLock.unlock() }

        guard captureDeviceID != kAudioObjectUnknown else { return false }

        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, captureDeviceID, nil) { [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let firstBuf = bufferList.first,
                  let rawPtr = firstBuf.mData,
                  firstBuf.mDataByteSize > 0 else {
                return
            }
            let byteCount = Int(firstBuf.mDataByteSize)
            let data = Data(bytes: rawPtr, count: byteCount)

            // Quick peak/RMS check for UI meter & idle silence detection
            let sampleCount = byteCount / MemoryLayout<Float32>.size
            let floatPtr = rawPtr.assumingMemoryBound(to: Float32.self)
            var sumSq: Float = 0
            var peak: Float = 0
            var i = 0
            while i < sampleCount {
                let s = abs(floatPtr[i])
                if s > peak { peak = s }
                sumSq += s * s
                i += 2 // sample every other for minimal realtime CPU
            }
            let rms = sampleCount > 0 ? sqrt(sumSq / Float(max(1, sampleCount / 2))) : 0
            let hasSignal = peak > 0.0005

            self.deliveryQueue.async { [weak self] in
                guard let self else { return }
                self.onAudioPCM?(data)
                self.levelFrameAccumulator += 1
                if self.levelFrameAccumulator >= 4 {
                    self.levelFrameAccumulator = 0
                    self.onAudioLevel?(min(1.0, rms * 2.5), hasSignal)
                }
            }
        }

        guard status == noErr, let validProcID = procID else {
            return false
        }

        let startStatus = AudioDeviceStart(captureDeviceID, validProcID)
        if startStatus != noErr {
            AudioDeviceDestroyIOProcID(captureDeviceID, validProcID)
            return false
        }

        self.deviceID = captureDeviceID
        self.ioProcID = validProcID
        self.isRunning = true
        return true
    }

    public func stop() {
        stateLock.lock()
        let devID = deviceID
        let procID = ioProcID
        let wasRunning = isRunning
        deviceID = kAudioObjectUnknown
        ioProcID = nil
        isRunning = false
        stateLock.unlock()

        if wasRunning, devID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(devID, procID)
            AudioDeviceDestroyIOProcID(devID, procID)
        }
    }
}

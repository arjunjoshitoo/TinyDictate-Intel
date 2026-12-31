import AudioToolbox
import AVFoundation
import Foundation

/// Records microphone audio and resamples it to 16 kHz mono Float32 for tinyasr.
///
/// Uses an input-only Audio Queue rather than AVAudioEngine: the engine stops
/// delivering audio whenever macOS reconfigures audio devices (for example
/// AirPods switching profile), both mid-recording and while the app sits idle.
/// A watchdog reopens the queue if audio still stops arriving.
final class Recorder {
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: 16_000,
                                          channels: 1,
                                          interleaved: false)!
    private let callbackQueue = DispatchQueue(label: "TinyDictate.recorder", qos: .userInteractive)
    private var queue: AudioQueueRef?
    private var watchdog: Timer?
    private var running = false

    private let lock = NSLock()
    private var samples: [Float] = []
    /// Uptime of the last buffer, and of the last buffer that was not digital silence.
    private var lastBuffer: TimeInterval = 0
    private var lastSignal: TimeInterval = 0
    private var smoothedLevel: Float = 0
    /// Smoothed microphone level, 0...1, for the recording HUD.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return smoothedLevel
    }

    static func ensureMicPermission(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { done(granted) }
            }
        default:
            done(false)
        }
    }

    func start() throws {
        guard !running else { return }
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        smoothedLevel = 0
        lock.unlock()
        try openQueue()
        running = true
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.checkFlow() }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    /// Stops recording and returns the captured audio (16 kHz mono).
    func stop() -> [Float] {
        guard running else { return [] }
        running = false
        watchdog?.invalidate()
        watchdog = nil
        closeQueue()
        lock.lock()
        let s = samples
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
        return s
    }

    private func openQueue() throws {
        let device = Microphones.deviceToUse()
        let rate = (device ?? Microphones.defaultInputID()).flatMap(Microphones.nominalSampleRate) ?? 48_000
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                           channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw Self.error("Cannot convert microphone format")
        }
        // Highest-quality sample-rate conversion down to tinyasr's 16 kHz.
        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering

        // The queue converts whatever the device delivers into this format.
        var description = inFormat.streamDescription.pointee
        var created: AudioQueueRef?
        let status = AudioQueueNewInputWithDispatchQueue(&created, &description, 0, callbackQueue) {
            [weak self] queue, buffer, _, _, _ in
            self?.handle(buffer: buffer, format: inFormat, converter: conv)
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }
        guard status == noErr, let q = created else {
            throw Self.error("Could not open the microphone (\(status))")
        }
        if let device, let uid = Microphones.uid(device) {
            var ref = Unmanaged.passUnretained(uid)
            let set = AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &ref,
                                            UInt32(MemoryLayout<Unmanaged<CFString>>.size))
            Log.write(set == noErr ? "recording with microphone device \(device)"
                                   : "could not select microphone \(device): \(set)")
        }
        // 20 ms buffers keep the HUD level smooth and responsive.
        let bytes = UInt32(rate / 50) * UInt32(MemoryLayout<Float>.size)
        for _ in 0..<6 {
            var buffer: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(q, bytes, &buffer) == noErr, let buffer {
                AudioQueueEnqueueBuffer(q, buffer, 0, nil)
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        lastBuffer = now
        lastSignal = now
        lock.unlock()
        let started = AudioQueueStart(q, nil)
        guard started == noErr else {
            AudioQueueDispose(q, true)
            throw Self.error("Could not start the microphone (\(started))")
        }
        queue = q
    }

    private func closeQueue() {
        guard let q = queue else { return }
        queue = nil
        AudioQueueStop(q, true)
        // Let callbacks already queued finish before their buffers are freed.
        callbackQueue.sync {}
        AudioQueueDispose(q, true)
    }

    /// Reopens the microphone if audio stopped arriving or turned to digital silence.
    private func checkFlow() {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let stalled = now - lastBuffer > 1.0
        let silent = now - lastSignal > 1.5
        lock.unlock()
        guard stalled || silent else { return }
        Log.write("microphone \(stalled ? "stopped delivering audio" : "delivered only silence"); reopening")
        closeQueue()
        do {
            try openQueue()
        } catch {
            Log.write("microphone reopen failed: \(error.localizedDescription)")
            lock.lock()
            lastBuffer = now
            lastSignal = now
            lock.unlock()
        }
    }

    /// Runs on `callbackQueue`.
    private func handle(buffer: AudioQueueBufferRef, format: AVAudioFormat, converter: AVAudioConverter) {
        let frames = Int(buffer.pointee.mAudioDataByteSize) / MemoryLayout<Float>.size
        guard frames > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let dst = input.floatChannelData?[0] else { return }
        let src = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
        dst.update(from: src, count: frames)
        input.frameLength = AVAudioFrameCount(frames)
        var hasSignal = false
        for i in 0..<frames where src[i] != 0 {
            hasSignal = true
            break
        }

        let outCap = AVAudioFrameCount(Double(frames) * 16_000.0 / format.sampleRate) + 128
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { return }
        var fed = false
        var conversionError: NSError?
        let status = converter.convert(to: out, error: &conversionError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return input
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        lastBuffer = now
        if hasSignal { lastSignal = now }
        guard status == .haveData || status == .inputRanDry,
              let ch = out.floatChannelData?[0], out.frameLength > 0 else { return }
        let n = Int(out.frameLength)
        var sum: Float = 0
        for i in 0..<n {
            sum += ch[i] * ch[i]
        }
        let rms = sqrt(sum / Float(n))
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = min(1, max(0, (db + 55) / 45))
        samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: n))
        smoothedLevel = smoothedLevel * 0.35 + normalized * 0.65
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "TinyDictate", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

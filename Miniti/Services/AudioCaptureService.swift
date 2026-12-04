import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import Accelerate

/// Keeps the fractional source position across IOProc callbacks. Output timestamps
/// follow the sample actually selected, rather than the beginning of each input buffer.
/// The IOProc owns this state; a source gap or format change starts a fresh epoch.
nonisolated struct ContinuousPCMResampler {
    private var position = 0.0
    private var previous: Float = 0
    private var expectedStart: TimeInterval?
    private var rate = 0.0

    mutating func process(_ input: UnsafeBufferPointer<Float>, rate inputRate: Double,
                          captureStart: TimeInterval, scale: Float,
                          output: UnsafeMutableBufferPointer<Float>) -> (count: Int, captureStart: TimeInterval) {
        guard !input.isEmpty, inputRate > 0, captureStart.isFinite else { return (0, captureStart) }
        if rate != inputRate || expectedStart.map({ abs($0 - captureStart) > max(2 / inputRate, 1 / 16000.0) }) == true {
            position = 0
        }
        rate = inputRate
        expectedStart = captureStart + Double(input.count) / inputRate
        let firstTime = captureStart + position / inputRate
        let step = inputRate / 16000
        var count = 0
        // Retain a fractional tail for interpolation with the next callback's first sample.
        while position <= Double(input.count - 1), count < output.count {
            let base = Int(floor(position))
            let left = base < 0 ? previous : input[base]
            let right = input[min(base + 1, input.count - 1)]
            output[count] = (left + (right - left) * Float(position - Double(base))) * scale
            position += step
            count += 1
        }
        position -= Double(input.count)
        previous = input[input.count - 1]
        return (count, firstTime)
    }
}

/// A bounded, timestamped stereo mixer. Its owner serializes enqueue/drain; neither
/// source's callback count sets the output clock. Channel 0 is mic, channel 1 system.
nonisolated struct CaptureSampleGrid: Sendable {
    static let rate = 16_000
    static let blockFrames = 320
    static let waitFrames = 8_000
    // The wait window plus two mixer blocks: insertion can straddle the oldest
    // block while the other source is missing. Inputs are inserted a block at a time.
    static let capacity = waitFrames + 2 * blockFrames
    struct Counters: Sendable {
        var micUnderflow = 0
        var systemUnderflow = 0
        var late = 0
        var overflow = 0
        var clockSlip = 0
        var schedulerGap = 0
    }
    private struct Source: Sendable {
        var samples = [Int16](repeating: 0, count: capacity)
        var positions = [Int](repeating: -1, count: capacity)
        var nextExpected: Int?
        mutating func insert(_ input: UnsafeBufferPointer<Int16>, start: Int, emitted: Int, counters: inout Counters) {
            if let nextExpected { counters.clockSlip += abs(start - nextExpected) }
            nextExpected = start + input.count
            for index in input.indices {
                let position = start + index
                guard position >= emitted else { counters.late += 1; continue }
                let slot = position % CaptureSampleGrid.capacity
                if positions[slot] >= emitted && positions[slot] != position { counters.overflow += 1 }
                samples[slot] = input[index]
                positions[slot] = position
            }
        }
        func settled(_ range: Range<Int>) -> Bool {
            // Ordered callbacks cannot fill a hole behind the source watermark.
            // Clock slips are counted/zero-filled immediately once both sources
            // pass the block, rather than waiting 500 ms for an impossible sample.
            (nextExpected ?? Int.min) >= range.upperBound
        }
        func sample(_ position: Int) -> Int16? {
            let slot = position % CaptureSampleGrid.capacity
            return positions[slot] == position ? samples[slot] : nil
        }
    }
    private var mic = Source()
    private var system = Source()
    private(set) var anchor: TimeInterval?
    private(set) var emitted = 0
    private(set) var capturedEnd = 0
    private(set) var counters = Counters()

    mutating func enqueue(_ input: UnsafeBufferPointer<Int16>, microphone: Bool, captureStart: TimeInterval) {
        guard !input.isEmpty, captureStart.isFinite else { return }
        if anchor == nil { anchor = captureStart }
        guard let anchor else { return }
        let start = Int(((captureStart - anchor) * Double(Self.rate)).rounded())
        capturedEnd = max(capturedEnd, start + input.count)
        if microphone { mic.insert(input, start: start, emitted: emitted, counters: &counters) }
        else { system.insert(input, start: start, emitted: emitted, counters: &counters) }
    }

    /// Live drains advance against host time. Finish drains only captured time and may
    /// emit a partial final block. The 500 ms wait includes the block's capture interval.
    mutating func drain(at now: TimeInterval, finishing: Bool = false, emit: (Data, Float, Float, TimeInterval) -> Void) {
        guard let anchor, now.isFinite else { return }
        let end = finishing ? capturedEnd : max(0, Int(((now - anchor) * Double(Self.rate)).rounded()))
        if !finishing, end - emitted > Self.rate {
            // After a suspended scheduler, older samples no longer fit in the source rings.
            // Count the gap and resume at retained capture time instead of replaying minutes
            // of silence in a burst. The transport starts/pads its epoch from this timestamp.
            let retainedStart = max(emitted, ((end - Self.waitFrames) / Self.blockFrames) * Self.blockFrames)
            counters.schedulerGap += retainedStart - emitted
            emitted = retainedStart
        }
        while emitted < end {
            let count = min(Self.blockFrames, end - emitted)
            if count < Self.blockFrames && !finishing { break }
            let range = emitted..<(emitted + count)
            let complete = mic.settled(range) && system.settled(range)
            guard finishing || complete || now - (anchor + Double(emitted) / Double(Self.rate)) >= 0.5 - 0.000_001 else { break }
            var data = Data(count: count * 4)
            var micSquare: Double = 0
            var systemSquare: Double = 0
            data.withUnsafeMutableBytes { raw in
                let output = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    let m = mic.sample(emitted + i)
                    let s = system.sample(emitted + i)
                    if m == nil { counters.micUnderflow += 1 }
                    if s == nil { counters.systemUnderflow += 1 }
                    output[2 * i] = m ?? 0
                    output[2 * i + 1] = s ?? 0
                    micSquare += Double(m ?? 0) * Double(m ?? 0)
                    systemSquare += Double(s ?? 0) * Double(s ?? 0)
                }
            }
            emitted += count
            emit(data, Float(sqrt(micSquare / Double(count))), Float(sqrt(systemSquare / Double(count))), anchor + Double(emitted - count) / Double(Self.rate))
        }
    }
}

@MainActor
final class AudioCaptureService: NSObject, ObservableObject, @unchecked Sendable {
    // Hardware objects below are confined to hardware.queue, never the main actor.
    nonisolated(unsafe) private var audioEngine: AVAudioEngine?
    nonisolated(unsafe) private var engineConfigObserver: Any?
    private let hardware: AudioHardwareExecutor
    private let microphoneRouteProbe: (@Sendable () -> MicRoute?)?
    private var captureGeneration = UUID()
    private var micGate: AudioCaptureDeliveryGate?
    private var systemGate: AudioCaptureDeliveryGate?
    nonisolated(unsafe) private var hardwareMicGate: AudioCaptureDeliveryGate?
    nonisolated(unsafe) private var hardwareSystemGate: AudioCaptureDeliveryGate?
    private var micRestartGeneration = UUID()
    private var micRouteChangePending = false
    private var inputRefreshTask: Task<Void, Never>?
    private var inputRefreshRequested = false
    var onHardwareFailure: (() -> Void)?
    var requiresRestart: Bool { hardware.isQuarantined }
    var routeChangeSleep: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }

    // System audio via Core Audio Process Tap (macOS 14.2+)
    // Uses AudioHardwareCreateProcessTap instead of ScreenCaptureKit to land
    // in "System Audio Recording Only" permission category (not Screen Recording).
    // IO proc callback on aggregate device → AVAudioConverter → ring buffer.
    nonisolated(unsafe) private var processTapID: AudioObjectID = kAudioObjectUnknown
    nonisolated(unsafe) private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    nonisolated(unsafe) private var tapDeviceProcID: AudioDeviceIOProcID?
    
    nonisolated(unsafe) var onAudioBuffer: (@Sendable (Data) -> Void)?
    nonisolated(unsafe) var onTimedAudioBuffer: (@Sendable (Data, TimeInterval) -> Void)?

    /// Ending-grace suspension. While true, captured audio is dropped before it reaches
    /// `onAudioBuffer` (mic, interleave, and direct system paths) so nothing lands in
    /// Deepgram, while level metering and tap callbacks keep running. Written on the main
    /// actor via suspend/resumeSending, read from audio threads. The gate sits before all
    /// sample accounting so the socket sample clock and source log pause together.
    nonisolated(unsafe) private(set) var isSendSuspended = false

    func suspendSending() {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        guard !isSendSuspended else { return }
        resetGridLocked(finishing: true)
        isSendSuspended = true
        DebugLogger.shared.log(.audio, "Audio sending suspended (ending grace)")
    }

    func resumeSending() {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        guard isSendSuspended else { return }
        isSendSuspended = false
        // Drop any stale system audio buffered while suspended.
        DebugLogger.shared.log(.audio, "Audio sending resumed")
    }

    private let targetSampleRate: Double = 16000
    private let targetChannels: AVAudioChannelCount = 1
    
    @Published var isCapturing = false
    @Published var microphoneLevel: Float = 0
    @Published var systemAudioLevel: Float = 0
    @Published var isMicActive = false
    @Published private(set) var microphoneCaptureIssue: String?
    nonisolated(unsafe) private var isMicActiveForWatchdog = false
    @Published var isSystemAudioActive = false

    /// An input device the user can pick instead of the system default.
    struct InputDevice: Identifiable, Equatable, Sendable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: String
    }

    /// Input devices with at least one input channel, excluding aggregates and the
    /// app's own tap devices. Refreshed on every device-list change.
    @Published private(set) var inputDevices: [InputDevice] = []
    /// Name of the device the mic engine is actually reading, once capture runs.
    @Published private(set) var activeInputDeviceName: String?
    /// True when the preferred microphone was not available and capture fell back to the
    /// system default.
    @Published private(set) var isUsingFallbackInputDevice = false
    /// UID of the microphone the user chose in Settings or the home mic menu; nil or
    /// empty means the system default. macOS moves the default input to earphones when
    /// they connect, which silently swapped a desk mic for AirPods (2026-09-28).
    var preferredInputDeviceUID: String? {
        didSet { if oldValue != preferredInputDeviceUID { preferredInputDeviceChanged() } }
    }
    nonisolated(unsafe) private var isSystemAudioActiveForWatchdog = false
    
    // MARK: - Timestamped stereo capture grid
    // The delivery lock owns both source queues and the monotonic scheduler.
    // Serializes the two capture callbacks when either can drive the stereo stream.
    private let deliveryLock = NSLock()
    nonisolated(unsafe) private var lastMicDeliveryAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private var lastSystemDeliveryAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private var sampleGrid = CaptureSampleGrid()
    nonisolated(unsafe) private var gridTimer: DispatchSourceTimer?
    nonisolated(unsafe) private var gridCallback: (@Sendable (Data) -> Void)?
    nonisolated private let runsGridTimer: Bool
    private let gridQueue = DispatchQueue(label: "com.miniti.captureGrid", qos: .userInteractive)

    nonisolated private func drainGridLocked(at now: TimeInterval, finishing: Bool = false) {
        sampleGrid.drain(at: now, finishing: finishing) { [self] data, micEnergy, sysEnergy, capturedAt in
            let frames = data.count / 4
            let start = capturedAt
            sourceLogLock.lock()
            if sourceEpochHostTime == nil { sourceEpochHostTime = start }
            sourceLog.append(SourceSample(startTime: start, endTime: start + Double(frames) / 16000,
                                          micEnergy: micEnergy, sysEnergy: sysEnergy))
            sourceLogLock.unlock()
            cumulativeSamplesSent += frames
            gridCallback?(data)
            onTimedAudioBuffer?(data, capturedAt)
        }
    }

    nonisolated private func enqueueGridLocked(_ samples: UnsafeBufferPointer<Int16>, microphone: Bool,
                                               captureStart: TimeInterval, callback: (@Sendable (Data) -> Void)?) {
        gridCallback = callback
        // Expire old blocks before insertion so the bounded source rings never overwrite
        // a block whose missing-source wait has already elapsed.
        for offset in stride(from: 0, to: samples.count, by: CaptureSampleGrid.blockFrames) {
            let count = min(CaptureSampleGrid.blockFrames, samples.count - offset)
            let start = captureStart + Double(offset) / 16000
            drainGridLocked(at: start)
            sampleGrid.enqueue(UnsafeBufferPointer(start: samples.baseAddress! + offset, count: count),
                               microphone: microphone, captureStart: start)
            drainGridLocked(at: start + Double(count) / 16000)
        }
        guard runsGridTimer, gridTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: gridQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.deliveryLock.lock()
            defer { self.deliveryLock.unlock() }
            guard self.gridTimer != nil, !self.isSendSuspended else { return }
            self.drainGridLocked(at: ProcessInfo.processInfo.systemUptime)
        }
        gridTimer = timer
        timer.resume()
    }

    nonisolated private func resetGridLocked(finishing: Bool) {
        gridTimer?.cancel()
        gridTimer = nil
        if finishing { drainGridLocked(at: 0, finishing: true) }
        if sampleGrid.capturedEnd > 0 {
            let c = sampleGrid.counters
            DebugLogger.shared.log(.audio, "Capture grid: emitted=\(sampleGrid.emitted), micUnderflow=\(c.micUnderflow), systemUnderflow=\(c.systemUnderflow), late=\(c.late), overflow=\(c.overflow), timestampDiscontinuity=\(c.clockSlip), schedulerGap=\(c.schedulerGap)")
        }
        sampleGrid = CaptureSampleGrid()
        gridCallback = nil
    }

    #if MINITI_TEST_HOST
    nonisolated func flushCaptureGridForTesting(at now: TimeInterval) {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        drainGridLocked(at: now)
    }
    nonisolated var captureGridCountersForTesting: CaptureSampleGrid.Counters {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        return sampleGrid.counters
    }
    #endif

    /// Silence is valid audio. Health requires actual converted buffers, not meter energy
    /// or an engine/socket that merely claims to be running.
    func hasRecentCaptureBuffers(microphone: Bool, systemAudio: Bool, at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        return (!microphone || (lastMicDeliveryAt > 0 && now - lastMicDeliveryAt < 2))
            && (!systemAudio || (lastSystemDeliveryAt > 0 && now - lastSystemDeliveryAt < 2))
    }

    private func resetDelivery() {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        resetGridLocked(finishing: true)
        lastMicDeliveryAt = 0
        lastSystemDeliveryAt = 0
    }
    
    // Display-level EMA only (no longer used for Deepgram AGC).
    nonisolated(unsafe) private var runningMicRMS: Float = 0.01
    nonisolated(unsafe) private var runningSysRMS: Float = 0.01
    private let rmsAlpha: Float = 0.05
    
    // MARK: - Runtime Diagnostics
    
    nonisolated(unsafe) private var sysInputFrameCount: Int = 0
    nonisolated(unsafe) private var sysOutputFrameCount: Int = 0
    nonisolated(unsafe) private var sysNonSilentCallbacks: Int = 0
    nonisolated(unsafe) private var sysSilentCallbacks: Int = 0
    nonisolated(unsafe) private var lastSystemHeartbeat: CFAbsoluteTime = 0
    nonisolated(unsafe) private var lastSystemCallbackAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private var lastSystemNonSilentAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private var lastSystemAutoRestartAt: CFAbsoluteTime = 0
    /// Rebuilds of a tap that has never carried signal this capture (see
    /// `shouldRebuildSilentFromBirthSystemTap`). Bounded so plain silence stops costing taps.
    nonisolated(unsafe) private var silentFromBirthRebuilds: Int = 0
    nonisolated(unsafe) private var systemCallbackWatchdogArmedAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private var lastSilenceCheck: CFAbsoluteTime = 0
    nonisolated(unsafe) private var lastSystemInputRMS: Float = 0
    // Post-recovery health tracking. After any system-tap recovery we watch the
    // next few heartbeats for the new tap being alive but silent (inRMS≈0 with
    // near-zero non-silent delta). If degraded heartbeats exceed the budget, we
    // escalate to a full capture restart (matching what user-initiated stop/continue does).
    nonisolated(unsafe) private var postRecoveryHeartbeatsRemaining: Int = 0
    nonisolated(unsafe) private var postRecoveryDegradedHeartbeats: Int = 0
    nonisolated(unsafe) private var postRecoveryBaselineCallbacks: Int = 0
    nonisolated(unsafe) private var postRecoveryBaselineNonSilent: Int = 0
    nonisolated(unsafe) private var lastFullRestartAt: CFAbsoluteTime = 0
    nonisolated(unsafe) private var isEscalatingFullRestart = false
    private var isRestartingMicAfterConfigChange = false
    private var isRestartingSystemAfterOutputChange = false
    private var lastOutputChangeRestartAt: CFAbsoluteTime = 0
    private var pendingMicRestartTask: Task<Void, Never>?
    private var pendingMicRetryTask: Task<Void, Never>?
    private var micRetryAttempt = 0
    private let maxMicRetryAttempts = 3
    private var pendingSystemRetryTask: Task<Void, Never>?
    private var systemCallbackWatchdogTask: Task<Void, Never>?
    /// Mic liveness: the engine can stop delivering buffers with every flag still green
    /// (an output-device switch stops an AVAudioEngine and posts a configuration change;
    /// a skipped restart left it dead, 2026-10-02 field report). Written on the audio
    /// thread, read by the mic watchdog on the main actor.
    nonisolated(unsafe) private var lastMicBufferAt: CFAbsoluteTime = 0
    private var micLivenessWatchdogTask: Task<Void, Never>?
    private var lastMicStallRecoveryAt: CFAbsoluteTime = 0
    private var systemRetryAttempt = 0
    private let maxSystemRetryAttempts = 4
    nonisolated(unsafe) private var expectsMicAudio = false
    nonisolated(unsafe) private var expectsSystemAudio = false
    private var lastMicRestartAt: CFAbsoluteTime = 0
    private var activeMicInputDeviceID: AudioDeviceID?
    private var activeMicInputSampleRate: Double = 0
    private var activeMicInputChannels: AVAudioChannelCount = 0
    
    // MARK: - Source Dominance Tracking
    // Speaker identity is channel-based in dual-source capture (ch0=mic, ch1=system).
    // These samples are still used as corroborating evidence when AppState reconciles
    // acoustic playback leaking into the mic channel; energy alone never assigns a
    // remote system transcript to "You".
    
    struct SourceSample {
        let startTime: Double    // seconds from recording start
        let endTime: Double      // seconds from recording start
        let micEnergy: Float     // Int16-scale RMS of mic buffer
        let sysEnergy: Float     // Int16-scale RMS of system buffer
    }

    private struct SourceSampleRing {
        private var storage: [SourceSample?]
        private var startIndex = 0
        private(set) var count = 0

        nonisolated init(capacity: Int) {
            storage = Array(repeating: nil, count: max(1, capacity))
        }

        nonisolated mutating func append(_ sample: SourceSample) {
            if count < storage.count {
                storage[(startIndex + count) % storage.count] = sample
                count += 1
            } else {
                storage[startIndex] = sample
                startIndex = (startIndex + 1) % storage.count
            }
        }

        nonisolated mutating func removeAll() {
            for index in storage.indices {
                storage[index] = nil
            }
            startIndex = 0
            count = 0
        }

        nonisolated func forEachChronological(_ body: (SourceSample) -> Void) {
            guard count > 0 else { return }
            for offset in 0..<count {
                if let sample = storage[(startIndex + offset) % storage.count] {
                    body(sample)
                }
            }
        }
    }
    
    /// Rolling log of per-buffer source dominance. Accessed from mic callback thread.
    private static let sourceLogCapacity = 6000
    nonisolated(unsafe) private var sourceLog: SourceSampleRing
    private let sourceLogLock = NSLock()
    /// Cumulative frames sent to Deepgram (per channel), for stream time.
    nonisolated(unsafe) private var cumulativeSamplesSent: Int = 0
    nonisolated(unsafe) private var sourceEpochHostTime: TimeInterval?
    
    /// Returns the dominant audio source for a given time range in the stream.
    /// - Returns: `.system` if system audio energy exceeded mic, `.mic` if mic was louder, `.unknown` if no data.
    enum AudioSource: Sendable { case mic, system, unknown }

    /// Whether Deepgram is receiving interleaved stereo (mic+system dual capture).
    var isSendingMultichannel: Bool {
        expectsMicAudio && expectsSystemAudio
    }

    /// Interleave mono Int16 mic (ch0) + system (ch1) into stereo PCM16.
    /// Pads system with silence when `sysCount < micCount`.
    nonisolated static func interleaveStereoInt16(
        mic: UnsafePointer<Int16>,
        micCount: Int,
        sys: UnsafePointer<Int16>,
        sysCount: Int
    ) -> Data {
        guard micCount > 0 else { return Data() }
        var data = Data(count: micCount * MemoryLayout<Int16>.size * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for i in 0..<micCount {
                out[i * 2] = mic[i]
                out[i * 2 + 1] = i < sysCount ? sys[i] : 0
            }
        }
        return data
    }

    nonisolated static func rmsInt16(_ samples: UnsafePointer<Int16>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sumSquares: Double = 0
        for index in 0..<count {
            let sample = Double(samples[index])
            sumSquares += sample * sample
        }
        return Float(sqrt(sumSquares / Double(count)))
    }
    
    nonisolated func dominantSource(from startTime: Double, to endTime: Double) -> AudioSource {
        sourceLogLock.lock()
        defer { sourceLogLock.unlock() }
        
        let windowStart = min(startTime, endTime) + (sourceEpochHostTime ?? 0)
        let windowEnd = max(startTime, endTime) + (sourceEpochHostTime ?? 0)
        let fallbackMidpoint = (windowStart + windowEnd) * 0.5
        let fallbackMaxDistance: Double = 1.5
        
        var micWeightedTotal: Double = 0
        var sysWeightedTotal: Double = 0
        var overlapSecondsTotal: Double = 0
        var nearestSample: SourceSample?
        var nearestDistance = Double.greatestFiniteMagnitude
        
        sourceLog.forEachChronological { sample in
            let overlapStart = max(windowStart, sample.startTime)
            let overlapEnd = min(windowEnd, sample.endTime)
            if overlapEnd > overlapStart {
                let overlapSeconds = overlapEnd - overlapStart
                micWeightedTotal += Double(sample.micEnergy) * overlapSeconds
                sysWeightedTotal += Double(sample.sysEnergy) * overlapSeconds
                overlapSecondsTotal += overlapSeconds
                return
            }
            
            let distance: Double
            if fallbackMidpoint < sample.startTime {
                distance = sample.startTime - fallbackMidpoint
            } else if fallbackMidpoint > sample.endTime {
                distance = fallbackMidpoint - sample.endTime
            } else {
                distance = 0
            }
            if distance < nearestDistance {
                nearestDistance = distance
                nearestSample = sample
            }
        }
        
        if overlapSecondsTotal <= 0 {
            guard let nearestSample, nearestDistance <= fallbackMaxDistance else {
                return .unknown
            }
            micWeightedTotal = Double(nearestSample.micEnergy)
            sysWeightedTotal = Double(nearestSample.sysEnergy)
            overlapSecondsTotal = nearestSample.endTime - nearestSample.startTime
        }
        
        // Mic must show speech-level energy to be considered dominant.
        // Keyboard typing / ambient noise (~50-300 RMS) should not count.
        let avgMicEnergy = overlapSecondsTotal > 0
            ? Float(micWeightedTotal / overlapSecondsTotal)
            : 0
        let micSpeechFloor: Float = 200
        if avgMicEnergy < micSpeechFloor {
            return .system
        }
        
        // Mic must be clearly louder than system (>2x) to tag as "You".
        return micWeightedTotal > sysWeightedTotal * 2.0 ? .mic : .system
    }
    
    /// Clears source log (call when starting a new recording).
    func resetSourceTracking() {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        sourceLogLock.lock()
        sourceLog.removeAll()
        cumulativeSamplesSent = 0
        sourceEpochHostTime = nil
        sourceLogLock.unlock()
    }

    /// Rebase only the reader. Capture evidence for queued frames remains in the ring.
    func rebaseSourceTracking(to captureTime: TimeInterval) {
        sourceLogLock.lock(); defer { sourceLogLock.unlock() }
        sourceEpochHostTime = captureTime
    }

    func skipSourceCapturePause(_ duration: TimeInterval) {
        sourceLogLock.lock(); defer { sourceLogLock.unlock() }
        if let origin = sourceEpochHostTime { sourceEpochHostTime = origin + duration }
    }

    #if DEBUG
    nonisolated func appendSourceSampleForTesting(
        startTime: Double,
        endTime: Double,
        micEnergy: Float,
        sysEnergy: Float
    ) {
        sourceLogLock.lock()
        sourceLog.append(
            SourceSample(
                startTime: startTime,
                endTime: endTime,
                micEnergy: micEnergy,
                sysEnergy: sysEnergy
            )
        )
        sourceLogLock.unlock()
    }
    #endif
    
    private let microphoneStart: (() async throws -> Void)?
    private let systemAudioStart: (() throws -> Void)?

    override convenience init() {
        self.init(microphoneStart: nil, systemAudioStart: nil)
    }

    /// Hardware boundary for deterministic startup/recovery tests without opening devices.
    init(microphoneStart: (() async throws -> Void)?, systemAudioStart: (() throws -> Void)?,
         hardware: AudioHardwareExecutor = AudioHardwareExecutor(),
         microphoneRouteProbe: (@Sendable () -> MicRoute?)? = nil) {
        self.runsGridTimer = microphoneStart == nil && systemAudioStart == nil
        self.microphoneStart = microphoneStart
        self.systemAudioStart = systemAudioStart
        self.hardware = hardware
        self.microphoneRouteProbe = microphoneRouteProbe
        sourceLog = SourceSampleRing(capacity: Self.sourceLogCapacity)
        super.init()
        hardware.onTimeout = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micGate?.close()
                self.systemGate?.close()
                self.microphoneCaptureIssue = AudioHardwareExecutor.Failure.unresponsive.localizedDescription
                self.onHardwareFailure?()
            }
        }
        if microphoneStart == nil, systemAudioStart == nil {
            Task { [weak self] in
                guard let self else { return }
                try? await hardware.run { self.monitorAudioDeviceChanges() }
                self.refreshInputDevices()
            }
        }
    }
    
    // MARK: - Audio Device Monitoring
    
    nonisolated private func monitorAudioDeviceChanges() {
        var inputAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &inputAddr, DispatchQueue.main
        ) { [weak self] _, _ in
            DebugLogger.shared.log(.audio, "Default input device changed")
            Task { @MainActor in
                self?.handleEngineConfigurationChange()
            }
        }

        var outputAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &outputAddr, DispatchQueue.main
        ) { [weak self] _, _ in
            DebugLogger.shared.log(.audio, "Default output device changed")
            Task { @MainActor in
                self?.handleDefaultOutputDeviceChange()
            }
        }

        // Device list changes catch Bluetooth/USB connect/disconnect events that
        // don't flip the default input/output (e.g. headphones connecting but system
        // keeping built-in as default). Without this we had silent recoveries with
        // no log trail to diagnose.
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &devicesAddr, DispatchQueue.main
        ) { [weak self] _, _ in
            DebugLogger.shared.log(
                .audio,
                "Audio device list changed"
            )
            Task { @MainActor in
                self?.refreshInputDevices()
                self?.preferredInputDeviceChanged()
            }
        }
    }

    // MARK: - Microphone selection

    func refreshInputDevices() {
        guard !hardware.isQuarantined else { return }
        inputRefreshRequested = true
        guard inputRefreshTask == nil else { return }
        inputRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inputRefreshTask = nil }
            repeat {
                self.inputRefreshRequested = false
                if let devices = try? await self.hardware.run({ Self.availableInputDevices() }), devices != self.inputDevices {
                    self.inputDevices = devices
                }
            } while self.inputRefreshRequested && !self.hardware.isQuarantined
        }
    }

    /// Enumerate input-capable devices. Aggregates are skipped: the app's own system-audio
    /// tap is one, and a user-made aggregate would double-capture.
    nonisolated static func availableInputDevices() -> [InputDevice] {
        var propSize: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize) == noErr else { return [] }
        let count = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &deviceIDs) == noErr else { return [] }
        var out: [InputDevice] = []
        for id in deviceIDs {
            guard streamChannelCount(id, scope: kAudioObjectPropertyScopeInput) > 0 else { continue }
            let transport = deviceTransportType(id) ?? 0
            if transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeVirtual { continue }
            guard let uid = deviceUID(id), !uid.isEmpty else { continue }
            out.append(InputDevice(id: id, uid: uid, name: deviceName(id) ?? uid, transport: transportTypeName(transport)))
        }
        return out
    }

    nonisolated private static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var nameRef: CFString?
        var nameSize = UInt32(MemoryLayout<CFString?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = withUnsafeMutablePointer(to: &nameRef) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, UnsafeMutableRawPointer(ptr))
        }
        return err == noErr ? (nameRef as String?) : nil
    }

    /// Which device the mic engine should open: the preferred UID when it is present,
    /// otherwise the system default. `usedFallback` is true when a preference was set
    /// but not found, so the UI can say so.
    nonisolated static func resolveInputDevice(
        preferredUID: String?,
        devices: [InputDevice],
        systemDefault: AudioDeviceID?
    ) -> (deviceID: AudioDeviceID?, usedFallback: Bool) {
        guard let preferredUID, !preferredUID.isEmpty else { return (systemDefault, false) }
        if let match = devices.first(where: { $0.uid == preferredUID }) { return (match.id, false) }
        return (systemDefault, true)
    }

    /// The preference changed, or the device list did: if the mic engine is reading a
    /// different device from the one now resolved, restart it through the same coalesced
    /// path a hardware reconfiguration uses.
    private func preferredInputDeviceChanged() {
        guard isCapturing, expectsMicAudio else { return }
        DebugLogger.shared.log(.audio, "Microphone selection changed — restarting mic tap (preferred=\(preferredInputDeviceUID ?? "default"))")
        handleEngineConfigurationChange()
    }
    
    nonisolated static func defaultInputDeviceInfo() -> String {
        return deviceInfo(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    nonisolated static func defaultOutputDeviceInfo() -> String {
        return deviceInfo(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    nonisolated private static func transportTypeName(_ t: UInt32) -> String {
        switch t {
        case kAudioDeviceTransportTypeBuiltIn: return "builtin"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypePCI: return "pci"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeFireWire: return "firewire"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetooth-le"
        case kAudioDeviceTransportTypeHDMI: return "hdmi"
        case kAudioDeviceTransportTypeDisplayPort: return "displayport"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        case kAudioDeviceTransportTypeAVB: return "avb"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        case kAudioDeviceTransportTypeContinuityCaptureWired: return "continuity-wired"
        case kAudioDeviceTransportTypeContinuityCaptureWireless: return "continuity-wireless"
        default: return "transport:0x" + String(t, radix: 16)
        }
    }

    /// Returns "Name (48000Hz, id:N, uid:..., transport=bluetooth, profile=bluetooth-hfp-like)".
    /// Used around recovery/stall
    /// events so we can tell in the debug log whether a Bluetooth/AirPlay handoff was
    /// in play.
    nonisolated static func detailedDeviceInfo(selector: AudioObjectPropertySelector) -> String {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        ) == noErr else { return "unknown (read error)" }

        var nameRef: CFString?
        var nameSize = UInt32(MemoryLayout<CFString?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = withUnsafeMutablePointer(to: &nameRef) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, UnsafeMutableRawPointer(ptr))
        }
        let name = (nameRef as String?) ?? "unknown"

        let sampleRate = deviceNominalSampleRate(deviceID)
        let transportType = deviceTransportType(deviceID)
        let transport = transportType.map(transportTypeName) ?? "transport:?"
        let uid = deviceUID(deviceID) ?? "uid:?"
        let inputChannels = streamChannelCount(deviceID, scope: kAudioObjectPropertyScopeInput)
        let outputChannels = streamChannelCount(deviceID, scope: kAudioObjectPropertyScopeOutput)
        let profile = deviceProfileHint(
            transportType: transportType,
            sampleRate: sampleRate,
            inputChannels: inputChannels,
            outputChannels: outputChannels
        )

        return "\(name) (\(Int(sampleRate))Hz, id:\(deviceID), uid:\(uid), transport=\(transport), inCh=\(inputChannels), outCh=\(outputChannels), profile=\(profile))"
    }

    nonisolated static func detailedOutputDeviceInfo() -> String {
        return detailedDeviceInfo(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    nonisolated static func detailedInputDeviceInfo() -> String {
        return detailedDeviceInfo(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    nonisolated static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        )
        return err == noErr ? deviceID : nil
    }
    
    nonisolated private static func formatSummary(_ asbd: AudioStreamBasicDescription) -> String {
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let sampleType = isFloat ? "float" : "int"
        return "\(Int(asbd.mSampleRate))Hz, \(asbd.mChannelsPerFrame)ch, \(sampleType)\(asbd.mBitsPerChannel), interleaved=\(!isNonInterleaved)"
    }
    
    nonisolated private static func deviceNominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var sampleRate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &sampleRate)
        return sampleRate
    }

    nonisolated private static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        var uidCF: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = withUnsafeMutablePointer(to: &uidCF) { ptr in
            AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        return err == noErr ? (uidCF as String?) : nil
    }
    
    nonisolated private static func deviceTransportType(_ deviceID: AudioDeviceID) -> UInt32? {
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transportType)
        return err == noErr ? transportType : nil
    }

    nonisolated private static func streamChannelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> UInt32 {
        var streamSize: UInt32 = 0
        var streamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize) == noErr,
              streamSize > 0 else { return 0 }

        let streamCount = Int(streamSize) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(deviceID, &streamAddr, 0, nil, &streamSize, &streams) == noErr else {
            return 0
        }

        return streams.reduce(UInt32(0)) { total, streamID in
            total + streamPhysicalFormat(streamID).mChannelsPerFrame
        }
    }

    nonisolated private static func streamPhysicalFormat(_ streamID: AudioStreamID) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(streamID, &addr, 0, nil, &size, &format)
        return format
    }

    nonisolated private static func deviceProfileHint(
        transportType: UInt32?,
        sampleRate: Double,
        inputChannels: UInt32,
        outputChannels: UInt32
    ) -> String {
        guard transportType == kAudioDeviceTransportTypeBluetooth ||
              transportType == kAudioDeviceTransportTypeBluetoothLE else {
            return "n/a"
        }
        if sampleRate <= 24_000 || (inputChannels > 0 && outputChannels <= 1) {
            return "bluetooth-hfp-like"
        }
        return "bluetooth-a2dp-like"
    }
    
    nonisolated private static func hasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var streamSize: UInt32 = 0
        var streamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize) == noErr
            && streamSize > 0
    }
    
    nonisolated private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let err = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        )
        return err == noErr ? deviceID : nil
    }

    /// Find a built-in output device to use as a stable clock source when the
    /// default output has a sample rate mismatch with the process tap (e.g.
    /// Bluetooth HFP at 24kHz vs tap at 48kHz).
    nonisolated private static func findBuiltInOutputDevice() -> AudioDeviceID? {
        var propSize: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize
        ) == noErr else { return nil }

        let count = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &deviceIDs
        ) == noErr else { return nil }

        for id in deviceIDs {
            guard let transportType = deviceTransportType(id) else { continue }
            guard transportType == kAudioDeviceTransportTypeBuiltIn else { continue }
            guard hasOutputStreams(id) else { continue }

            return id
        }
        return nil
    }

    nonisolated private static func deviceInfo(selector: AudioObjectPropertySelector) -> String {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        ) == noErr else { return "unknown (read error)" }
        
        var nameRef: CFString?
        var nameSize = UInt32(MemoryLayout<CFString?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = withUnsafeMutablePointer(to: &nameRef) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, UnsafeMutableRawPointer(ptr))
        }
        let name = (nameRef as String?) ?? "unknown"
        
        var sampleRate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(deviceID, &rateAddr, 0, nil, &rateSize, &sampleRate)
        
        return "\(name) (\(Int(sampleRate))Hz, id:\(deviceID))"
    }
    
    deinit {
        gridTimer?.cancel()
        systemMonoScratch.deinitialize(count: systemDSPScratchCapacity)
        systemMonoScratch.deallocate()
        systemScaledScratch.deinitialize(count: systemDSPScratchCapacity)
        systemScaledScratch.deallocate()
        systemInt16Scratch.deinitialize(count: systemDSPScratchCapacity)
        systemInt16Scratch.deallocate()
    }
    
    private func resetRuntimeDiagnostics() {
        sysInputFrameCount = 0
        sysOutputFrameCount = 0
        sysNonSilentCallbacks = 0
        sysSilentCallbacks = 0
        lastSystemHeartbeat = CFAbsoluteTimeGetCurrent()
        lastSystemCallbackAt = lastSystemHeartbeat
        lastSystemNonSilentAt = lastSystemHeartbeat
        lastSystemAutoRestartAt = 0
        silentFromBirthRebuilds = 0
        systemCallbackWatchdogArmedAt = lastSystemHeartbeat
        lastSilenceCheck = 0
        sysCallbackCount = 0
        postRecoveryHeartbeatsRemaining = 0
        postRecoveryDegradedHeartbeats = 0
        postRecoveryBaselineCallbacks = 0
        postRecoveryBaselineNonSilent = 0
        lastSystemInputRMS = 0
    }

    /// Begin watching the next few heartbeats for recovery that's technically
    /// "complete" (tap started, callbacks firing) but silent (inRMS≈0, no non-silent
    /// delta). Called at the end of every recovery path.
    private func beginPostRecoveryHealthCheck(reason: String) {
        postRecoveryHeartbeatsRemaining = 3
        postRecoveryDegradedHeartbeats = 0
        postRecoveryBaselineCallbacks = sysCallbackCount
        postRecoveryBaselineNonSilent = sysNonSilentCallbacks
        DebugLogger.shared.log(
            .audio,
            "Post-recovery health check armed (reason=\(reason))"
        )
    }
    
    nonisolated private func currentGridSampleCount() -> Int {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        return min(CaptureSampleGrid.capacity, max(0, sampleGrid.capturedEnd - sampleGrid.emitted))
    }

    private func setSystemAudioActive(_ active: Bool) {
        isSystemAudioActive = active
        isSystemAudioActiveForWatchdog = active
    }
    
    private func setMicActive(_ active: Bool) {
        if active { microphoneCaptureIssue = nil }
        isMicActive = active
        isMicActiveForWatchdog = active
    }
    
    func startCapture(microphone: Bool, systemAudio: Bool) async throws {
        #if MINITI_TEST_HOST
        if AccountUITestHarness.isActive { isCapturing = true; return }
        #endif
        stopCapture()
        let generation = captureGeneration
        try await hardware.run { }
        guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
        
        DebugLogger.shared.log(.audio, "startCapture(mic=\(microphone), sys=\(systemAudio))")

        resetRuntimeDiagnostics()
        pendingMicRetryTask?.cancel()
        pendingMicRetryTask = nil
        micRetryAttempt = 0
        pendingSystemRetryTask?.cancel()
        pendingSystemRetryTask = nil
        systemRetryAttempt = 0
        expectsMicAudio = microphone
        expectsSystemAudio = systemAudio
        var capturedAny = false
        var retryMicrophone = false
        microphoneCaptureIssue = nil
        
        if microphone {
            do {
                try await startMicrophoneCapture()
                guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
                capturedAny = true
                setMicActive(true)
            } catch {
                guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
                if error is AudioHardwareExecutor.Failure { throw error }
                DebugLogger.shared.log(.audio, "Mic capture FAILED: \(error.localizedDescription)")
                setMicActive(false)
                stopMicrophoneCapture()
                if case AudioCaptureError.microphonePermissionDenied = error {
                    microphoneCaptureIssue = "Microphone access is off. Enable miniti in System Settings, Privacy & Security, Microphone."
                } else {
                    retryMicrophone = true
                    microphoneCaptureIssue = "Your microphone could not start. Retrying. You can stop and choose the built-in microphone in Settings, Recording."
                }
                if !systemAudio { throw error }
            }
        }
        
        if systemAudio {
            do {
                try await startSystemAudioCapture()
                guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
                capturedAny = true
                setSystemAudioActive(true)
            } catch {
                guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
                if error is AudioHardwareExecutor.Failure { throw error }
                DebugLogger.shared.log(.audio, "System audio FAILED: \(error.localizedDescription)")
                setSystemAudioActive(false)
                if case AudioCaptureError.systemAudioPermissionDenied = error {
                    // Permission errors should not auto-retry.
                } else if capturedAny {
                    scheduleSystemTapRetry(
                        reason: "initial start failed",
                        mixWithMic: microphone
                    )
                }
                if !capturedAny { throw error }
            }
        }
        
        isCapturing = capturedAny
        if retryMicrophone { scheduleMicRestartRetry(reason: "initial start failed") }
        startSystemCallbackWatchdogIfNeeded()
        startMicLivenessWatchdogIfNeeded()
        DebugLogger.shared.log(.audio, "Capture result: mic=\(isMicActive), sys=\(isSystemAudioActive)")
    }
    
    func stopCapture() {
        captureGeneration = UUID()
        micRestartGeneration = UUID()
        micRouteChangePending = false
        isEscalatingFullRestart = false
        isRestartingMicAfterConfigChange = false
        isRestartingSystemAfterOutputChange = false
        #if MINITI_TEST_HOST
        if AccountUITestHarness.isActive { isCapturing = false; return }
        #endif
        if isCapturing {
            let ringNow = currentGridSampleCount()
            DebugLogger.shared.log(
                .audio,
                "Capture stop summary: micBuf=\(micBufferCount), sysCb=\(sysCallbackCount), sysNonSilent=\(sysNonSilentCallbacks), gridQueued=\(ringNow)"
            )
        }
        stopMicrophoneCapture()
        stopSystemAudioCapture()
        pendingMicRestartTask?.cancel()
        pendingMicRestartTask = nil
        pendingMicRetryTask?.cancel()
        pendingMicRetryTask = nil
        micRetryAttempt = 0
        pendingSystemRetryTask?.cancel()
        pendingSystemRetryTask = nil
        systemCallbackWatchdogTask?.cancel()
        systemCallbackWatchdogTask = nil
        micLivenessWatchdogTask?.cancel()
        micLivenessWatchdogTask = nil
        systemRetryAttempt = 0
        expectsMicAudio = false
        expectsSystemAudio = false
        isCapturing = false
        isSendSuspended = false
        setMicActive(false)
        setSystemAudioActive(false)
        microphoneCaptureIssue = nil
        resetDelivery()
    }
    
    // MARK: - Microphone Capture
    
    nonisolated(unsafe) private var micBufferCount: Int = 0
    /// Test hook: buffers the mic tap has delivered since the engine last started.
    var micBufferCountForTesting: Int { micBufferCount }
    nonisolated(unsafe) private var lastMicHeartbeat: CFAbsoluteTime = 0
    
    private func startMicrophoneCapture(skipPermissionCheck: Bool = false) async throws {
        let generation = captureGeneration
        if let microphoneStart {
            try await microphoneStart()
            guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
            return
        }
        if !skipPermissionCheck {
            let granted = await requestMicrophonePermission()
            guard granted else {
                DebugLogger.shared.log(.audio, "Mic permission DENIED")
                throw AudioCaptureError.microphonePermissionDenied
            }
        }
        
        guard generation == captureGeneration, !Task.isCancelled else { throw CancellationError() }
        let gate = AudioCaptureDeliveryGate()
        micGate?.close()
        micGate = gate
        let preferred = preferredInputDeviceUID
        do {
            let snapshot = try await hardware.run { try self.startMicrophoneHardware(preferredUID: preferred, gate: gate) }
            guard generation == captureGeneration, gate.isOpen, !Task.isCancelled else { throw CancellationError() }
            activeMicInputDeviceID = snapshot.deviceID
            activeMicInputSampleRate = snapshot.sampleRate
            activeMicInputChannels = snapshot.channels
            activeInputDeviceName = snapshot.name
            isUsingFallbackInputDevice = snapshot.usedFallback
        } catch {
            gate.close()
            hardware.cleanup { self.stopMicrophoneHardware(expected: gate) }
            if error is AudioHardwareExecutor.Failure { microphoneCaptureIssue = error.localizedDescription }
            throw error
        }
    }

    private struct MicHardwareSnapshot: Sendable {
        let deviceID: AudioDeviceID
        let sampleRate: Double
        let channels: AVAudioChannelCount
        let name: String?
        let usedFallback: Bool
    }

    nonisolated private func startMicrophoneHardware(preferredUID: String?, gate: AudioCaptureDeliveryGate) throws -> MicHardwareSnapshot {
        DebugLogger.shared.log(.audio, "Default input device: \(Self.detailedInputDeviceInfo())")
        
        guard gate.isOpen else { throw CancellationError() }
        let devices = Self.availableInputDevices()
        let resolved = Self.resolveInputDevice(preferredUID: preferredUID, devices: devices, systemDefault: Self.defaultInputDeviceID())
        guard let inputID = resolved.deviceID, devices.contains(where: { $0.id == inputID }) else {
            throw AudioCaptureError.inputDeviceUnavailable
        }
        hardwareMicGate = gate
        audioEngine = AVAudioEngine()
        guard let audioEngine else { throw AudioCaptureError.formatCreationFailed }
        var started = false
        defer { if !started { stopMicrophoneHardware(expected: gate) } }
        
        let inputNode = audioEngine.inputNode
        // Point the input unit at the chosen microphone before reading its format. Without
        // this the engine follows the system default, which macOS moves to earphones the
        // moment they connect.
        var chosenDeviceID: AudioDeviceID? = nil
        if let preferred = preferredUID, !preferred.isEmpty {
            if resolved.usedFallback {
                DebugLogger.shared.log(.audio, "Preferred microphone not available (uid=\(preferred)); using the system default")
            } else if let deviceID = resolved.deviceID, let unit = inputNode.audioUnit {
                var device = deviceID
                let err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
                if err == noErr {
                    chosenDeviceID = deviceID
                    DebugLogger.shared.log(.audio, "Mic input device set to preferred: \(Self.deviceName(deviceID) ?? "?") (id:\(deviceID), transport=\(Self.deviceTransportType(deviceID).map(Self.transportTypeName) ?? "?"))")
                } else {
                    DebugLogger.shared.log(.audio, "FAILED to select preferred microphone (err=\(err)); using the system default")
                }
            }
        }
        let usedFallback = resolved.usedFallback || (preferredUID.map { !$0.isEmpty } == true && chosenDeviceID == nil)
        let nodeFormat = inputNode.outputFormat(forBus: 0)
        
        DebugLogger.shared.log(.audio, "Mic input format: \(nodeFormat.sampleRate)Hz, \(nodeFormat.channelCount)ch, \(nodeFormat.commonFormat.rawValue)fmt")
        
        guard nodeFormat.sampleRate > 0 && nodeFormat.channelCount > 0 else {
            DebugLogger.shared.log(.audio, "INVALID input format (0Hz or 0ch) — audio device may be unavailable")
            throw AudioCaptureError.formatCreationFailed
        }

        let actualDevice = chosenDeviceID ?? inputID
        
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: true
        ) else { throw AudioCaptureError.formatCreationFailed }
        
        DebugLogger.shared.log(.audio, "Mic converter armed (dynamic input format) → \(targetSampleRate)Hz")
        micBufferCount = 0
        lastMicHeartbeat = CFAbsoluteTimeGetCurrent()
        lastMicBufferAt = CFAbsoluteTimeGetCurrent()
        
        let onBuffer = onAudioBuffer
        let hasCallback = onBuffer != nil
        DebugLogger.shared.log(.audio, "Mic tap installing (callback \(hasCallback ? "set" : "nil — monitoring only"))")
        
        let targetRate = targetSampleRate
        // Pass nil tap format to follow the node's current hardware format and avoid
        // install-time format mismatches during route changes (e.g., AirPods connect).
        let converter = MicrophonePCMConverter(outputFormat: outputFormat)
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, time in
            guard let self else { return }
            gate.perform {
                self.processAudioBuffer(buffer, converter: converter, outputFormat: outputFormat, targetRate: targetRate, captureTime: time, callback: onBuffer, gate: gate)
            }
        }
        
        guard gate.isOpen else { throw CancellationError() }
        try audioEngine.start()
        guard gate.isOpen else { throw CancellationError() }
        DebugLogger.shared.log(.audio, "Mic AVAudioEngine started")
        
        // Handle audio device changes (e.g. AirPods switching to HFP when Zoom grabs the mic).
        // Without this, the engine silently stops producing buffers after the hardware reconfigures.
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard gate.isOpen else { return }
                self?.handleEngineConfigurationChange()
            }
        }
        started = true
        return MicHardwareSnapshot(deviceID: actualDevice, sampleRate: nodeFormat.sampleRate,
                                   channels: nodeFormat.channelCount, name: Self.deviceName(actualDevice), usedFallback: usedFallback)
    }
    
    /// Restart mic capture after audio hardware changes (Bluetooth codec switch, device unplug, etc.).
    /// Rebuilding the engine avoids format-mismatch crashes during route transitions.
    func handleEngineConfigurationChange() {
        guard isCapturing, expectsMicAudio, !hardware.isQuarantined else { return }
        // Do not cancel an in-flight start. Check the settled route once it finishes.
        guard !isRestartingMicAfterConfigChange else {
            micRouteChangePending = true
            return
        }
        pendingMicRestartTask?.cancel()
        let request = UUID()
        micRestartGeneration = request
        let generation = captureGeneration
        pendingMicRestartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.micRestartGeneration == request { self.pendingMicRestartTask = nil } }
            do { try await self.routeChangeSleep() } catch { return }
            guard !Task.isCancelled, generation == self.captureGeneration,
                  self.micRestartGeneration == request, self.isCapturing, self.expectsMicAudio else { return }
            guard !self.isRestartingMicAfterConfigChange else { self.micRouteChangePending = true; return }
            self.isRestartingMicAfterConfigChange = true
            defer { self.finishMicRestart(generation: generation) }
            do {
                let preferred = self.preferredInputDeviceUID
                let route = try await self.hardware.run { self.microphoneRoute(preferredUID: preferred) }
                guard !Task.isCancelled, generation == self.captureGeneration,
                      self.micRestartGeneration == request else { return }
                guard let route else {
                    self.stopMicrophoneCapture()
                    self.setMicActive(false)
                    self.scheduleMicRestartRetry(reason: "input route is temporarily unavailable")
                    return
                }
                let changed = route.deviceID != self.activeMicInputDeviceID
                    || abs(route.sampleRate - self.activeMicInputSampleRate) > 0.1
                    || route.channels != self.activeMicInputChannels
                guard Self.shouldRestartMicAfterConfigChange(hasMeaningfulInputChange: changed,
                                                            engineRunning: route.running) else { return }
                self.lastMicRestartAt = CFAbsoluteTimeGetCurrent()
                self.stopMicrophoneCapture()
                try await self.startMicrophoneCapture(skipPermissionCheck: true)
                guard generation == self.captureGeneration, !Task.isCancelled else { return }
                self.setMicActive(true)
                self.micRetryAttempt = 0
                DebugLogger.shared.log(.audio, "Mic restarted after settled route change")
            } catch {
                guard generation == self.captureGeneration, !Task.isCancelled else { return }
                self.setMicActive(false)
                DebugLogger.shared.log(.audio, "Mic route recovery failed: \(error.localizedDescription)")
                self.scheduleMicRestartRetry(reason: "route change restart failed")
            }
        }
    }

    private func finishMicRestart(generation: UUID) {
        guard generation == captureGeneration else { return }
        isRestartingMicAfterConfigChange = false
        if micRouteChangePending {
            micRouteChangePending = false
            handleEngineConfigurationChange()
        }
    }

    struct MicRoute: Sendable {
        let deviceID: AudioDeviceID
        let sampleRate: Double
        let channels: AVAudioChannelCount
        let running: Bool
    }

    nonisolated private func microphoneRoute(preferredUID: String?) -> MicRoute? {
        if let microphoneRouteProbe { return microphoneRouteProbe() }
        let devices = Self.availableInputDevices()
        let selected = Self.resolveInputDevice(preferredUID: preferredUID, devices: devices,
                                               systemDefault: Self.defaultInputDeviceID())
        guard let id = selected.deviceID, devices.contains(where: { $0.id == id }) else { return nil }
        let rate = Self.deviceNominalSampleRate(id)
        let channels = Self.streamChannelCount(id, scope: kAudioDevicePropertyScopeInput)
        guard rate.isFinite, rate > 0, channels > 0 else { return nil }
        return MicRoute(deviceID: id, sampleRate: rate, channels: channels, running: audioEngine?.isRunning ?? false)
    }

    private func handleDefaultOutputDeviceChange() {
        let generation = captureGeneration
        guard isCapturing, isSystemAudioActive else { return }
        guard !isRestartingSystemAfterOutputChange else { return }
        
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastOutputChangeRestartAt > 0.6 else { return }
        lastOutputChangeRestartAt = now
        isRestartingSystemAfterOutputChange = true
        
        DebugLogger.shared.log(.audio, "Output device changed during capture — scheduling system tap restart")
        
        Task { @MainActor [weak self] in
            guard let self, generation == self.captureGeneration else { return }
            defer { if generation == self.captureGeneration { self.isRestartingSystemAfterOutputChange = false } }
            
            // Allow CoreAudio route change to settle before rebuilding aggregate device.
            do { try await self.routeChangeSleep() } catch { return }
            guard self.isCapturing, generation == self.captureGeneration, !Task.isCancelled else { return }
            
            let mixWithMic = self.isMicActive
            do {
                self.stopSystemAudioCapture()
                try await self.startSystemAudioCapture()
                self.setSystemAudioActive(true)
                let restartedAt = CFAbsoluteTimeGetCurrent()
                self.lastSystemNonSilentAt = restartedAt
                self.lastSystemCallbackAt = restartedAt
                self.lastSystemAutoRestartAt = restartedAt
                self.beginPostRecoveryHealthCheck(reason: "output-change restart")
                DebugLogger.shared.log(.audio, "System tap restart complete after output change")
            } catch {
                guard generation == self.captureGeneration, !Task.isCancelled else { return }
                self.setSystemAudioActive(false)
                DebugLogger.shared.log(.audio, "System tap restart FAILED after output change: \(error.localizedDescription)")
                if case AudioCaptureError.systemAudioPermissionDenied = error {
                    // Permission errors should not auto-retry.
                } else {
                    self.scheduleSystemTapRetry(
                        reason: "output-change restart failed",
                        mixWithMic: mixWithMic
                    )
                }
            }
        }
    }

    private func scheduleMicRestartRetry(reason: String) {
        let generation = captureGeneration
        guard isCapturing, expectsMicAudio, !hardware.isQuarantined else { return }
        guard pendingMicRetryTask == nil else { return }
        guard micRetryAttempt < maxMicRetryAttempts else {
            microphoneCaptureIssue = "Your microphone is unavailable. Stop and choose the built-in microphone in Settings, Recording, then try again."
            DebugLogger.shared.log(
                .audio,
                "Mic auto-retry exhausted (\(micRetryAttempt) attempts), reason=\(reason)"
            )
            return
        }
        
        micRetryAttempt += 1
        let attempt = micRetryAttempt
        let delayNanos: UInt64 = [500_000_000, 1_500_000_000, 3_000_000_000][min(attempt - 1, 2)]
        let delaySec = String(format: "%.1f", Double(delayNanos) / 1_000_000_000)
        DebugLogger.shared.log(
            .audio,
            "Scheduling mic restart retry \(attempt)/\(maxMicRetryAttempts) in \(delaySec)s (\(reason))"
        )
        
        pendingMicRetryTask = Task { @MainActor [weak self] in
            guard let self, generation == self.captureGeneration else { return }
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, generation == self.captureGeneration else { return }
            self.pendingMicRetryTask = nil
            guard self.isCapturing, self.expectsMicAudio else { return }
            guard !self.isMicActive else {
                self.micRetryAttempt = 0
                return
            }
            
            guard !self.isRestartingMicAfterConfigChange else { self.micRouteChangePending = true; return }
            self.isRestartingMicAfterConfigChange = true
            defer { self.finishMicRestart(generation: generation) }
            DebugLogger.shared.log(.audio, "Mic restart retry \(attempt)/\(self.maxMicRetryAttempts): attempting")
            
            self.stopMicrophoneCapture()
            do {
                try await self.startMicrophoneCapture(skipPermissionCheck: true)
                self.setMicActive(true)
                self.micRetryAttempt = 0
                DebugLogger.shared.log(.audio, "Mic restart retry succeeded")
                // PCM routing resumes mic-driven stereo on the first real mic buffer.
                // The healthy system tap does not need to be rebuilt for this handover.
            } catch {
                guard generation == self.captureGeneration, !Task.isCancelled else { return }
                self.setMicActive(false)
                self.stopMicrophoneCapture()
                DebugLogger.shared.log(.audio, "Mic restart retry FAILED: \(error.localizedDescription)")
                self.scheduleMicRestartRetry(reason: "retry \(attempt) failed")
            }
        }
    }
    
    nonisolated static func shouldRecoverSystemCallbackStall(
        expectsSystemAudio: Bool,
        isSystemAudioActive: Bool,
        isRecoveryInProgress: Bool,
        callbackGap: CFAbsoluteTime,
        timeSinceWatchdogArmed: CFAbsoluteTime,
        callbackCount: Int,
        timeSinceLastRestart: CFAbsoluteTime
    ) -> Bool {
        guard expectsSystemAudio, isSystemAudioActive, !isRecoveryInProgress else { return false }
        guard callbackGap > 6, timeSinceLastRestart > 45 else { return false }
        return callbackCount > 10 || timeSinceWatchdogArmed > 8
    }

    /// A configuration change restarts the mic when the input actually changed, or when the
    /// engine is no longer running: AVAudioEngine stops on every configuration change and
    /// does not restart itself.
    nonisolated static func shouldRestartMicAfterConfigChange(
        hasMeaningfulInputChange: Bool,
        engineRunning: Bool
    ) -> Bool {
        hasMeaningfulInputChange || !engineRunning
    }

    /// Mic liveness rule: the mic is wanted and reported active, no restart is already under
    /// way, and no buffer has arrived for longer than `micStallGap`. The restart cooldown keeps
    /// a mic that truly cannot start from being rebuilt every tick.
    nonisolated static let micStallGap: CFAbsoluteTime = 6
    nonisolated static let micStallRestartCooldown: CFAbsoluteTime = 15

    nonisolated static func shouldRecoverMicStall(
        expectsMicAudio: Bool,
        isMicActive: Bool,
        isRecoveryInProgress: Bool,
        bufferGap: CFAbsoluteTime,
        timeSinceLastRecovery: CFAbsoluteTime
    ) -> Bool {
        guard expectsMicAudio, isMicActive, !isRecoveryInProgress else { return false }
        guard bufferGap > micStallGap else { return false }
        return timeSinceLastRecovery > micStallRestartCooldown
    }

    nonisolated static let silentFromBirthGap: CFAbsoluteTime = 10
    nonisolated static let silentFromBirthCooldown: CFAbsoluteTime = 30
    nonisolated static let maxSilentFromBirthRebuilds = 2

    /// A process tap created while macOS was still showing the system-audio permission
    /// prompt keeps firing callbacks but never carries audio, even after the user clicks
    /// Allow; only a fresh tap does. That is every first recording on a new install
    /// (2026-10-15 field report: a first meeting that transcribed nothing from the call).
    /// The silent-stall detector needs prior signal, so it never sees this. Rebuild a tap
    /// that has been alive for `silentFromBirthGap` without a single non-silent callback,
    /// at most `maxSilentFromBirthRebuilds` times, `silentFromBirthCooldown` apart. Plain
    /// silence (nothing playing) just costs two cheap rebuilds and nothing audible.
    nonisolated static func shouldRebuildSilentFromBirthSystemTap(
        expectsSystemAudio: Bool,
        isSystemAudioActive: Bool,
        isRecoveryInProgress: Bool,
        isSendSuspended: Bool,
        callbackCount: Int,
        nonSilentCallbacks: Int,
        silenceDuration: CFAbsoluteTime,
        timeSinceLastRestart: CFAbsoluteTime,
        rebuildsSoFar: Int
    ) -> Bool {
        guard expectsSystemAudio, isSystemAudioActive, !isRecoveryInProgress, !isSendSuspended else { return false }
        guard nonSilentCallbacks == 0, callbackCount >= 60 else { return false }
        guard rebuildsSoFar < maxSilentFromBirthRebuilds else { return false }
        guard silenceDuration > silentFromBirthGap else { return false }
        return timeSinceLastRestart > silentFromBirthCooldown
    }

    private func startMicLivenessWatchdogIfNeeded() {
        micLivenessWatchdogTask?.cancel()
        micLivenessWatchdogTask = nil
        guard isCapturing, expectsMicAudio else { return }

        micLivenessWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled,
                      let self,
                      self.isCapturing,
                      self.expectsMicAudio else { break }
                await self.checkMicLivenessWatchdog()
            }
        }
    }

    private func checkMicLivenessWatchdog() async {
        let generation = captureGeneration
        let now = CFAbsoluteTimeGetCurrent()
        let bufferGap = now - lastMicBufferAt
        let recoveryInProgress = isRestartingMicAfterConfigChange
            || pendingMicRestartTask != nil
            || pendingMicRetryTask != nil
            || isEscalatingFullRestart
        guard Self.shouldRecoverMicStall(
            expectsMicAudio: expectsMicAudio,
            isMicActive: isMicActive,
            isRecoveryInProgress: recoveryInProgress,
            bufferGap: bufferGap,
            timeSinceLastRecovery: lastMicStallRecoveryAt > 0 ? now - lastMicStallRecoveryAt : .infinity
        ) else { return }

        lastMicStallRecoveryAt = now
        DebugLogger.shared.log(
            .audio,
            "Mic engine silent for \(String(format: "%.1f", bufferGap))s (buffers=\(micBufferCount)): restarting mic tap"
        )
        isRestartingMicAfterConfigChange = true
        defer { finishMicRestart(generation: generation) }
        stopMicrophoneCapture()
        do {
            try await startMicrophoneCapture(skipPermissionCheck: true)
            setMicActive(true)
            DebugLogger.shared.log(.audio, "Mic stall recovery complete")
        } catch {
            guard generation == captureGeneration, !Task.isCancelled else { return }
            setMicActive(false)
            DebugLogger.shared.log(.audio, "Mic stall recovery FAILED: \(error.localizedDescription)")
            scheduleMicRestartRetry(reason: "mic stall recovery failed")
        }
    }

    private func startSystemCallbackWatchdogIfNeeded() {
        systemCallbackWatchdogTask?.cancel()
        systemCallbackWatchdogTask = nil
        guard isCapturing, expectsSystemAudio else { return }

        systemCallbackWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled,
                      let self,
                      self.isCapturing,
                      self.expectsSystemAudio else { break }
                await self.checkSystemCallbackWatchdog()
            }
        }
    }

    private func checkSystemCallbackWatchdog() async {
        let now = CFAbsoluteTimeGetCurrent()
        let callbackGap = now - lastSystemCallbackAt
        let timeSinceRestart = lastSystemAutoRestartAt > 0
            ? now - lastSystemAutoRestartAt
            : .infinity
        let recoveryInProgress = isRestartingSystemAfterOutputChange
            || isEscalatingFullRestart
            || pendingSystemRetryTask != nil

        guard Self.shouldRecoverSystemCallbackStall(
            expectsSystemAudio: expectsSystemAudio,
            isSystemAudioActive: isSystemAudioActiveForWatchdog,
            isRecoveryInProgress: recoveryInProgress,
            callbackGap: callbackGap,
            timeSinceWatchdogArmed: now - systemCallbackWatchdogArmedAt,
            callbackCount: sysCallbackCount,
            timeSinceLastRestart: timeSinceRestart
        ) else { return }

        // Claim the shared cooldown before suspending so the silent-buffer detector cannot
        // schedule a second recovery for the same Core Audio failure.
        lastSystemAutoRestartAt = now
        DebugLogger.shared.log(
            .audio,
            "System tap appears callback-stalled (\(String(format: "%.1f", callbackGap))s without callbacks), scheduling restart"
        )
        await recoverSystemTapAfterCallbackStall(
            mixWithMic: isMicActiveForWatchdog,
            callbackGap: callbackGap
        )
    }
    
    /// `isSilentFromBirthRebuild` marks a rebuild of a tap that has never carried audio:
    /// the tap may simply have nothing to carry yet, so the post-recovery health check is
    /// skipped (it would escalate ordinary silence into a full mic and system restart)
    /// and the rebuild is abandoned if signal arrived while it was waiting to run.
    private func recoverSystemTapAfterSilentStall(
        mixWithMic: Bool,
        silenceDuration: CFAbsoluteTime,
        isSilentFromBirthRebuild: Bool = false
    ) async {
        let generation = captureGeneration
        guard isCapturing, isSystemAudioActive, expectsSystemAudio else { return }
        guard !isRestartingSystemAfterOutputChange else { return }
        isRestartingSystemAfterOutputChange = true
        defer { if generation == captureGeneration { isRestartingSystemAfterOutputChange = false } }

        DebugLogger.shared.log(
            .audio,
            "System tap recovery starting after \(String(format: "%.1f", silenceDuration))s near-silence"
        )

        try? await Task.sleep(nanoseconds: 250_000_000)
        guard isCapturing, generation == captureGeneration, !Task.isCancelled else { return }
        if isSilentFromBirthRebuild, sysNonSilentCallbacks > 0 {
            // The call started while this was queued; a rebuild now would only drop audio.
            DebugLogger.shared.log(.audio, "System tap started carrying audio before the rebuild, leaving it alone")
            return
        }

        do {
                stopSystemAudioCapture()
            try await startSystemAudioCapture()
            setSystemAudioActive(true)
            let restartedAt = CFAbsoluteTimeGetCurrent()
            lastSystemNonSilentAt = restartedAt
            lastSystemCallbackAt = restartedAt
            lastSystemAutoRestartAt = restartedAt
            if !isSilentFromBirthRebuild {
                beginPostRecoveryHealthCheck(reason: "silent-stall recovery")
            }
            DebugLogger.shared.log(.audio, "System tap recovery complete")
        } catch {
            guard generation == captureGeneration, !Task.isCancelled else { return }
            setSystemAudioActive(false)
            DebugLogger.shared.log(.audio, "System tap recovery FAILED: \(error.localizedDescription)")
            if case AudioCaptureError.systemAudioPermissionDenied = error {
                // Permission errors should not auto-retry.
            } else {
                scheduleSystemTapRetry(
                    reason: "silent-stall recovery failed",
                    mixWithMic: mixWithMic
                )
            }
        }
    }
    
    /// Second-tier recovery when the first system-tap restart came back empty
    /// (callbacks firing but inRMS≈0 across multiple heartbeats). Mirrors what
    /// happens when the user hits stop → continue: full teardown of both mic +
    /// system, then a fresh startCapture. Only fires from the post-recovery
    /// health check, with its own cooldown so it can't loop.
    private func escalateFullCaptureRestart(
        microphone: Bool,
        systemAudio: Bool,
        reason: String
    ) async {
        guard isCapturing, !Task.isCancelled else { return }
        guard !isEscalatingFullRestart else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastFullRestartAt > 60.0 else {
            DebugLogger.shared.log(
                .audio,
                "Full capture restart suppressed (cooldown, reason=\(reason))"
            )
            return
        }
        isEscalatingFullRestart = true
        lastFullRestartAt = now
        // startCapture resets this flag with the retired capture generation.

        DebugLogger.shared.log(
            .audio,
            "Full capture restart starting (reason=\(reason))"
        )

        do {
            try await startCapture(microphone: microphone, systemAudio: systemAudio)
            DebugLogger.shared.log(.audio, "Full capture restart complete")
        } catch {
            guard !Task.isCancelled else { return }
            DebugLogger.shared.log(.audio, "Full capture restart FAILED: \(error.localizedDescription)")
        }
    }

    private func recoverSystemTapAfterCallbackStall(
        mixWithMic: Bool,
        callbackGap: CFAbsoluteTime
    ) async {
        let generation = captureGeneration
        guard isCapturing, isSystemAudioActive, expectsSystemAudio else { return }
        guard !isRestartingSystemAfterOutputChange else { return }
        isRestartingSystemAfterOutputChange = true
        defer { if generation == captureGeneration { isRestartingSystemAfterOutputChange = false } }
        
        DebugLogger.shared.log(
            .audio,
            "System tap callback-stall recovery starting after \(String(format: "%.1f", callbackGap))s without callbacks"
        )
        
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard isCapturing, generation == captureGeneration, !Task.isCancelled else { return }
        
        do {
                stopSystemAudioCapture()
            try await startSystemAudioCapture()
            setSystemAudioActive(true)
            let restartedAt = CFAbsoluteTimeGetCurrent()
            lastSystemNonSilentAt = restartedAt
            lastSystemCallbackAt = restartedAt
            lastSystemAutoRestartAt = restartedAt
            beginPostRecoveryHealthCheck(reason: "callback-stall recovery")
            DebugLogger.shared.log(.audio, "System tap callback-stall recovery complete")
        } catch {
            guard generation == captureGeneration, !Task.isCancelled else { return }
            setSystemAudioActive(false)
            DebugLogger.shared.log(.audio, "System tap callback-stall recovery FAILED: \(error.localizedDescription)")
            if case AudioCaptureError.systemAudioPermissionDenied = error {
                // Permission errors should not auto-retry.
            } else {
                scheduleSystemTapRetry(
                    reason: "callback-stall recovery failed",
                    mixWithMic: mixWithMic
                )
            }
        }
    }
    
    private func scheduleSystemTapRetry(reason: String, mixWithMic: Bool) {
        let generation = captureGeneration
        guard isCapturing, expectsSystemAudio, !hardware.isQuarantined else { return }
        guard pendingSystemRetryTask == nil else { return }
        guard systemRetryAttempt < maxSystemRetryAttempts else {
            DebugLogger.shared.log(
                .audio,
                "System tap auto-retry exhausted (\(systemRetryAttempt) attempts), reason=\(reason)"
            )
            return
        }
        
        systemRetryAttempt += 1
        let attempt = systemRetryAttempt
        let delaySeconds = min(8, 1 << max(0, attempt - 1))
        DebugLogger.shared.log(
            .audio,
            "Scheduling system tap retry \(attempt)/\(maxSystemRetryAttempts) in \(delaySeconds)s (\(reason))"
        )
        
        pendingSystemRetryTask = Task { @MainActor [weak self] in
            guard let self, generation == self.captureGeneration else { return }
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            guard !Task.isCancelled, generation == self.captureGeneration else { return }
            self.pendingSystemRetryTask = nil
            guard self.isCapturing, self.expectsSystemAudio else { return }
            guard !self.isSystemAudioActive else {
                self.systemRetryAttempt = 0
                return
            }
            guard !self.isRestartingSystemAfterOutputChange else {
                self.scheduleSystemTapRetry(
                    reason: "retry deferred; restart in progress",
                    mixWithMic: mixWithMic
                )
                return
            }
            
            do {
                self.stopSystemAudioCapture()
                try await self.startSystemAudioCapture()
                self.setSystemAudioActive(true)
                self.systemRetryAttempt = 0
                // The fresh tap starts its own silence clock, so the silent-from-birth
                // rule does not spend an attempt on it a second after it was created.
                self.lastSystemNonSilentAt = CFAbsoluteTimeGetCurrent()
                DebugLogger.shared.log(.audio, "System tap auto-retry succeeded")
            } catch {
                guard generation == self.captureGeneration, !Task.isCancelled else { return }
                self.setSystemAudioActive(false)
                DebugLogger.shared.log(.audio, "System tap auto-retry FAILED: \(error.localizedDescription)")
                if case AudioCaptureError.systemAudioPermissionDenied = error {
                    return
                }
                self.scheduleSystemTapRetry(reason: "retry failed", mixWithMic: mixWithMic)
            }
        }
    }
    
    private func stopMicrophoneCapture() {
        guard let gate = micGate else { return }
        gate.close()
        micGate = nil
        hardware.cleanup { self.stopMicrophoneHardware(expected: gate) }
    }

    nonisolated private func stopMicrophoneHardware(expected gate: AudioCaptureDeliveryGate) {
        guard hardwareMicGate === gate else { return }
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            engineConfigObserver = nil
        }
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        hardwareMicGate = nil
    }

    private func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }
    
    // MARK: - System Audio Capture (Core Audio Process Tap)
    // Uses AudioHardwareCreateProcessTap + aggregate device instead of
    // ScreenCaptureKit. This gets classified as "System Audio Recording Only"
    // in macOS 15+ (like Granola), avoiding the invasive Screen Recording
    // permission and per-window Gatekeeper popups.
    
    private func startSystemAudioCapture() async throws {
        if let systemAudioStart { return try systemAudioStart() }
        let generation = captureGeneration
        let gate = AudioCaptureDeliveryGate()
        systemGate?.close()
        systemGate = gate
        let multichannel = expectsMicAudio && expectsSystemAudio
        do {
            try await hardware.run { try self.startSystemAudioHardware(gate: gate, multichannel: multichannel) }
            guard generation == captureGeneration, gate.isOpen, !Task.isCancelled else { throw CancellationError() }
            pendingSystemRetryTask?.cancel()
            pendingSystemRetryTask = nil
            systemRetryAttempt = 0
        } catch {
            gate.close()
            hardware.cleanup { self.stopSystemAudioHardware(expected: gate) }
            throw error
        }
    }

    nonisolated private func startSystemAudioHardware(gate: AudioCaptureDeliveryGate, multichannel: Bool) throws {
        guard gate.isOpen else { throw CancellationError() }
        hardwareSystemGate = gate
        var started = false
        defer {
            if !started {
                stopSystemAudioHardware(expected: gate)
            }
        }
        
        // 1. Create a global stereo tap capturing all processes
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = .unmuted
        tapDescription.name = "MinitiAudioTap"
        tapDescription.isPrivate = true
        
        var tapID: AudioObjectID = kAudioObjectUnknown
        var err = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard err == noErr else {
            DebugLogger.shared.log(.audio, "AudioHardwareCreateProcessTap FAILED: osstatus=\(err)")
            throw AudioCaptureError.systemAudioPermissionDenied
        }
        processTapID = tapID
        DebugLogger.shared.log(.audio, "System audio process tap created (#\(tapID))")
        
        // 2. Read tap's native audio format
        var tapFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        err = AudioObjectGetPropertyData(tapID, &formatAddr, 0, nil, &formatSize, &tapFormat)
        guard err == noErr else {
            DebugLogger.shared.log(.audio, "Read tap format FAILED: osstatus=\(err)")
            throw AudioCaptureError.formatCreationFailed
        }
        DebugLogger.shared.log(.audio, "System tap format: \(Self.formatSummary(tapFormat))")
        
        // 3. Pick a clock source for the aggregate device.
        // The process tap captures ALL system audio from the mixer regardless
        // of which device clocks the aggregate — it only needs a stable clock.
        // The built-in output shares the same hardware oscillator as the system
        // mixer, so there is zero drift. External devices (Bluetooth, USB, HDMI)
        // have independent oscillators — even when sample rates nominally match,
        // real clock drift accumulates and can cause the tap to deliver silent
        // buffers (especially severe with Bluetooth HFP at 24kHz vs tap at
        // 48kHz). Always prefer built-in; fall back to default output only if
        // no built-in device exists.
        var clockDeviceID: AudioDeviceID
        var clockSource: String
        
        if let builtInID = Self.findBuiltInOutputDevice() {
            clockDeviceID = builtInID
            let rate = Self.deviceNominalSampleRate(builtInID)
            clockSource = "built-in output (\(Int(rate))Hz)"
        } else if let defaultID = Self.defaultOutputDeviceID() {
            clockDeviceID = defaultID
            let rate = Self.deviceNominalSampleRate(defaultID)
            clockSource = "default output fallback (\(Int(rate))Hz, no built-in found)"
        } else {
            DebugLogger.shared.log(.audio, "No output device available for aggregate clock source")
            throw AudioCaptureError.systemAudioSetupFailed
        }
        
        guard let outputUID = Self.deviceUID(clockDeviceID) else {
            DebugLogger.shared.log(.audio, "Get clock device UID FAILED")
            throw AudioCaptureError.systemAudioSetupFailed
        }
        DebugLogger.shared.log(.audio, "Aggregate clock source: \(clockSource)")
        
        // 4. Create private aggregate device with the tap
        let aggregateUID = UUID().uuidString
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MinitiSystemAudioTap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                ]
            ]
        ]
        
        var aggDeviceID: AudioObjectID = kAudioObjectUnknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggDeviceID)
        guard err == noErr else {
            DebugLogger.shared.log(.audio, "Create aggregate device FAILED: osstatus=\(err)")
            throw AudioCaptureError.systemAudioSetupFailed
        }
        aggregateDeviceID = aggDeviceID
        DebugLogger.shared.log(.audio, "Aggregate device created (#\(aggDeviceID))")
        
        // 5. Determine the actual IO format for the aggregate device.
        // IMPORTANT: the aggregate device's stream format may differ from the
        // tap format (e.g., 24kHz 1ch vs tap's 48kHz 2ch). We MUST use the
        // aggregate device's format for the IO proc buffer interpretation.
        var ioFormat = tapFormat  // fallback
        var ioFmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var ioFmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtErr = AudioObjectGetPropertyData(aggDeviceID, &ioFmtAddr, 0, nil, &ioFmtSize, &ioFormat)
        if fmtErr == noErr && ioFormat.mSampleRate > 0 {
            DebugLogger.shared.log(.audio, "Aggregate input format: \(Self.formatSummary(ioFormat))")
        } else {
            ioFormat = tapFormat
            DebugLogger.shared.log(.audio, "Aggregate format read failed (\(fmtErr)) — using tap format")
        }
        
        guard let inputFormat = AVAudioFormat(streamDescription: &ioFormat) else {
            throw AudioCaptureError.formatCreationFailed
        }
        
        let directCallback = onAudioBuffer
        let targetRate = targetSampleRate
        lastSystemHeartbeat = CFAbsoluteTimeGetCurrent()
        lastSystemCallbackAt = lastSystemHeartbeat
        systemCallbackWatchdogArmedAt = lastSystemHeartbeat
        DebugLogger.shared.log(.audio, "System path routing: multichannel=\(multichannel), callback=\(directCallback != nil)")
        
        // 6. IO proc callback on a custom dispatch queue. Uses direct vDSP
        // for mono downmix + decimation + Float→Int16 (no AVAudioConverter).
        let queue = DispatchQueue(label: "com.miniti.systemAudioTap", qos: .userInteractive)
        
        var procID: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggDeviceID, queue) { [weak self] _, inInputData, inputTime, _, _ in
            guard let self else { return }
            gate.perform {
                self.processSystemAudioCallback(
                    inInputData: inInputData,
                    captureTime: inputTime.pointee,
                    inputFormat: inputFormat,
                    targetRate: targetRate,
                    mixWithMic: multichannel,
                    directCallback: directCallback,
                    gate: gate
                )
            }
        }
        guard err == noErr else {
            DebugLogger.shared.log(.audio, "Create IO proc FAILED: osstatus=\(err)")
            throw AudioCaptureError.systemAudioSetupFailed
        }
        tapDeviceProcID = procID
        
        // 7. Start the aggregate device
        guard gate.isOpen else { throw CancellationError() }
        err = AudioDeviceStart(aggDeviceID, procID)
        guard err == noErr else {
            DebugLogger.shared.log(.audio, "Start aggregate device FAILED: osstatus=\(err)")
            throw AudioCaptureError.systemAudioSetupFailed
        }

        DebugLogger.shared.log(.audio, "System audio tap started. Output device: \(Self.detailedOutputDeviceInfo())")
        guard gate.isOpen else { throw CancellationError() }
        started = true
    }
    
    private func stopSystemAudioCapture() {
        guard let gate = systemGate else { return }
        gate.close()
        systemGate = nil
        hardware.cleanup { self.stopSystemAudioHardware(expected: gate) }
    }

    nonisolated private func stopSystemAudioHardware(expected gate: AudioCaptureDeliveryGate) {
        guard hardwareSystemGate === gate else { return }
        // 1. Stop and destroy IO proc
        if aggregateDeviceID != kAudioObjectUnknown {
            if let procID = tapDeviceProcID {
                AudioDeviceStop(aggregateDeviceID, procID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
                tapDeviceProcID = nil
            }
            // 2. Destroy aggregate device
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        
        // 3. Destroy process tap
        if processTapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(processTapID)
            processTapID = kAudioObjectUnknown
        }
        hardwareSystemGate = nil
    }
    
    // MARK: - System Audio IO Callback
    // Uses direct vDSP for conversion (mono downmix + decimation + Float→Int16).
    // AVAudioConverter was producing silent/garbled output in this context.
    
    nonisolated(unsafe) private var lastSystemLevelUpdate: CFAbsoluteTime = 0
    nonisolated(unsafe) private var sysCallbackCount: Int = 0
    nonisolated(unsafe) private var systemResampler = ContinuousPCMResampler()
    private let systemDSPScratchCapacity = 65_536
    nonisolated(unsafe) private let systemMonoScratch: UnsafeMutablePointer<Float> = {
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: 65_536)
        pointer.initialize(repeating: 0, count: 65_536)
        return pointer
    }()
    nonisolated(unsafe) private let systemScaledScratch: UnsafeMutablePointer<Float> = {
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: 65_536)
        pointer.initialize(repeating: 0, count: 65_536)
        return pointer
    }()
    nonisolated(unsafe) private let systemInt16Scratch: UnsafeMutablePointer<Int16> = {
        let pointer = UnsafeMutablePointer<Int16>.allocate(capacity: 65_536)
        pointer.initialize(repeating: 0, count: 65_536)
        return pointer
    }()
    
    nonisolated private func processSystemAudioCallback(
        inInputData: UnsafePointer<AudioBufferList>,
        captureTime: AudioTimeStamp,
        inputFormat: AVAudioFormat,
        targetRate: Double,
        mixWithMic: Bool,
        directCallback: (@Sendable (Data) -> Void)?,
        gate: AudioCaptureDeliveryGate
    ) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let firstBuffer = bufferList.first else { return }
        guard let rawData = firstBuffer.mData else { return }
        let byteCount = Int(firstBuffer.mDataByteSize)
        guard byteCount > 0 else { return }
        
        let asbd = inputFormat.streamDescription.pointee
        let isFloatFormat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)
        let bytesPerSample = bitsPerChannel / 8
        guard bytesPerSample > 0 else { return }
        
        let channels = max(1, Int(inputFormat.channelCount))
        let isInterleaved = inputFormat.isInterleaved
        let totalSamples = byteCount / bytesPerSample
        
        // Determine frame count and channel layout
        let framesPerChannel: Int
        if isInterleaved {
            framesPerChannel = totalSamples / channels
        } else {
            // Non-interleaved: each buffer is one channel
            framesPerChannel = totalSamples
        }
        guard framesPerChannel > 0 else { return }
        
        let maximumOutputFrames = Int(ceil(Double(framesPerChannel + 1) * targetRate / inputFormat.sampleRate))
        guard framesPerChannel <= systemDSPScratchCapacity,
              maximumOutputFrames <= systemDSPScratchCapacity else {
            DebugLogger.shared.log(.audio, "System callback exceeded DSP scratch capacity: input=\(framesPerChannel)")
            return
        }
        let inputCaptureStart = captureTime.mFlags.contains(.hostTimeValid)
            ? AVAudioTime.seconds(forHostTime: captureTime.mHostTime)
            : ProcessInfo.processInfo.systemUptime - Double(framesPerChannel) / inputFormat.sampleRate
        if sysCallbackCount == 0 { systemResampler = ContinuousPCMResampler() }

        // One-time format diagnostic
        if sysCallbackCount == 0 {
            let formatLabel = isFloatFormat ? "float\(bitsPerChannel)" : "int\(bitsPerChannel)"
            let resampleMode = "continuous(\(inputFormat.sampleRate / targetRate)x)"
            let diag = "System callback format: \(inputFormat.sampleRate)Hz, \(channels)ch, \(formatLabel), interleaved=\(isInterleaved), frames=\(framesPerChannel), mode=\(resampleMode), buffers=\(bufferList.count), bytes=\(byteCount)"
            DebugLogger.shared.log(.audio, diag)
        }
        
        // Step 1: Downmix to mono Float buffer. Supports float and Int16 input.
        let mono = systemMonoScratch
        if isFloatFormat {
            let floatPtr = rawData.assumingMemoryBound(to: Float.self)
            if isInterleaved && channels >= 2 {
                // Interleaved: [L0 R0 L1 R1 ...] — add L+R with stride, then halve
                vDSP_vadd(floatPtr, vDSP_Stride(channels),
                          floatPtr + 1, vDSP_Stride(channels),
                          mono, 1, vDSP_Length(framesPerChannel))
                var half: Float = 0.5
                vDSP_vsmul(mono, 1, &half, mono, 1, vDSP_Length(framesPerChannel))
            } else if !isInterleaved && channels >= 2 && bufferList.count >= 2,
                      let rightData = bufferList[1].mData {
                let leftPtr = rawData.assumingMemoryBound(to: Float.self)
                let rightPtr = rightData.assumingMemoryBound(to: Float.self)
                vDSP_vadd(leftPtr, 1, rightPtr, 1, mono, 1, vDSP_Length(framesPerChannel))
                var half: Float = 0.5
                vDSP_vsmul(mono, 1, &half, mono, 1, vDSP_Length(framesPerChannel))
            } else {
                mono.update(from: floatPtr, count: framesPerChannel)
            }
        } else if bitsPerChannel == 16 {
            let intPtr = rawData.assumingMemoryBound(to: Int16.self)
            if isInterleaved && channels >= 2 {
                for i in 0..<framesPerChannel {
                    let base = i * channels
                    mono[i] = (Float(intPtr[base]) + Float(intPtr[base + 1])) * 0.5
                }
            } else if !isInterleaved && channels >= 2 && bufferList.count >= 2,
                      let rightData = bufferList[1].mData {
                let leftPtr = rawData.assumingMemoryBound(to: Int16.self)
                let rightPtr = rightData.assumingMemoryBound(to: Int16.self)
                for i in 0..<framesPerChannel {
                    mono[i] = (Float(leftPtr[i]) + Float(rightPtr[i])) * 0.5
                }
            } else {
                for i in 0..<framesPerChannel {
                    mono[i] = Float(intPtr[i])
                }
            }
        } else {
            if sysCallbackCount == 0 {
                DebugLogger.shared.log(.audio, "Unsupported system tap format: bits=\(bitsPerChannel), flags=\(asbd.mFormatFlags)")
            }
            return
        }
        
        var meanSquare: Float = 0
        vDSP_measqv(mono, 1, &meanSquare, vDSP_Length(framesPerChannel))
        let inputRMS = sqrt(meanSquare)
        let normalizedInputRMS = isFloatFormat ? inputRMS : (inputRMS / 32767.0)
        let now = CFAbsoluteTimeGetCurrent()
        lastSystemCallbackAt = now
        
        sysInputFrameCount += framesPerChannel
        lastSystemInputRMS = normalizedInputRMS
        if normalizedInputRMS > 0.0003 {
            sysNonSilentCallbacks += 1
            lastSystemNonSilentAt = now
        } else {
            sysSilentCallbacks += 1
        }
        
        // Calculate system audio level (throttled to ~20Hz). Keep display normalized to 0...1.
        if now - lastSystemLevelUpdate > 0.05 {
            lastSystemLevelUpdate = now
            Task { @MainActor [weak self] in
                    guard gate.isOpen else { return }
                self?.systemAudioLevel = min(1.0, normalizedInputRMS)
            }
            runningSysRMS = runningSysRMS * (1 - rmsAlpha) + normalizedInputRMS * rmsAlpha
        }
        
        // Step 2: Preserve resampling phase and the time of the first output sample.
        let scaled = systemScaledScratch
        let resampled = systemResampler.process(UnsafeBufferPointer(start: mono, count: framesPerChannel),
            rate: inputFormat.sampleRate, captureStart: inputCaptureStart, scale: isFloatFormat ? 32767 : 1,
            output: UnsafeMutableBufferPointer(start: scaled, count: systemDSPScratchCapacity))
        let outputFrames = resampled.count
        guard outputFrames > 0 else { return }

        // Step 3: Clamp to Int16 range
        var lo: Float = -32768
        var hi: Float = 32767
        vDSP_vclip(scaled, 1, &lo, &hi, scaled, 1, vDSP_Length(outputFrames))
        
        // Step 4: Float32 → Int16
        let int16Out = systemInt16Scratch
        vDSP_vfix16(scaled, 1, int16Out, 1, vDSP_Length(outputFrames))
        sysOutputFrameCount += outputFrames
        
        sysCallbackCount += 1
        if sysCallbackCount == 1 {
            let first5 = (0..<min(5, outputFrames)).map { String(int16Out[$0]) }
            var monoMsq: Float = 0
            vDSP_measqv(mono, 1, &monoMsq, vDSP_Length(framesPerChannel))
            DebugLogger.shared.log(.audio, "System first output: frames=\(outputFrames), samples=[\(first5.joined(separator: ", "))], inRMS=\(String(format: "%.5f", normalizedInputRMS)), monoRMS=\(String(format: "%.4f", sqrt(monoMsq)))")
        }
        
        // Silence detection safety net (every 2s). With the built-in clock
        // source, tap stalls should not occur, but this catches unknown edge
        // cases — primarily Bluetooth route/profile changes mid-call. Threshold
        // tightened from 18s to 8s in v1.24.0 to halve the transcript gap seen
        // when headphones connect mid-meeting.
        if now - lastSilenceCheck > 2.0 {
            lastSilenceCheck = now
            let silenceDuration = now - lastSystemNonSilentAt
            let hadPriorSignal = sysNonSilentCallbacks >= 40
            let cooldownElapsed = (now - lastSystemAutoRestartAt) > 30.0
            // Real post-call silence is exactly this detector's trigger condition, so a
            // deliberate ending-grace suspension must not provoke a tap rebuild.
            if hadPriorSignal && cooldownElapsed && silenceDuration > 8.0 && !isSendSuspended {
                lastSystemAutoRestartAt = now
                DebugLogger.shared.log(
                    .audio,
                    "System tap appears stalled (silent \(String(format: "%.1f", silenceDuration))s after prior signal), scheduling restart"
                )
                Task { @MainActor [weak self] in
                    guard gate.isOpen else { return }
                    await self?.recoverSystemTapAfterSilentStall(
                        mixWithMic: mixWithMic,
                        silenceDuration: silenceDuration
                    )
                }
            } else if Self.shouldRebuildSilentFromBirthSystemTap(
                expectsSystemAudio: expectsSystemAudio,
                isSystemAudioActive: isSystemAudioActiveForWatchdog,
                isRecoveryInProgress: isEscalatingFullRestart,
                isSendSuspended: isSendSuspended,
                callbackCount: sysCallbackCount,
                nonSilentCallbacks: sysNonSilentCallbacks,
                silenceDuration: silenceDuration,
                timeSinceLastRestart: lastSystemAutoRestartAt > 0 ? now - lastSystemAutoRestartAt : .infinity,
                rebuildsSoFar: silentFromBirthRebuilds
            ) {
                lastSystemAutoRestartAt = now
                silentFromBirthRebuilds += 1
                DebugLogger.shared.log(
                    .audio,
                    "System tap has never carried audio (silent \(String(format: "%.1f", silenceDuration))s since start, callbacks=\(sysCallbackCount), rebuild \(silentFromBirthRebuilds)/\(Self.maxSilentFromBirthRebuilds)), rebuilding in case it was created during the permission prompt"
                )
                Task { @MainActor [weak self] in
                    guard gate.isOpen else { return }
                    await self?.recoverSystemTapAfterSilentStall(
                        mixWithMic: mixWithMic,
                        silenceDuration: silenceDuration,
                        isSilentFromBirthRebuild: true
                    )
                }
            }
        }
        
        if now - lastSystemHeartbeat > 10.0 {
            lastSystemHeartbeat = now
            let ringNow = currentGridSampleCount()
            let nonSilentPct = sysCallbackCount > 0
                ? (Double(sysNonSilentCallbacks) / Double(sysCallbackCount) * 100.0)
                : 0
            DebugLogger.shared.log(
                .audio,
                "System heartbeat: callbacks=\(sysCallbackCount), inFrames=\(sysInputFrameCount), outFrames=\(sysOutputFrameCount), inRMS=\(String(format: "%.5f", normalizedInputRMS)), nonSilent=\(String(format: "%.1f", nonSilentPct))%, gridQueued=\(ringNow)"
            )
            if sysCallbackCount > 60 && sysNonSilentCallbacks == 0 {
                DebugLogger.shared.log(.audio, "System warning: tap callbacks are active but all buffers are near-silent")
            }

            // Post-recovery health evaluation: measure whether the recovered tap is
            // actually passing audio (not just firing empty callbacks). Delta-based
            // because cumulative %nonSilent barely moves after a long good stretch.
            if postRecoveryHeartbeatsRemaining > 0 {
                let deltaCallbacks = sysCallbackCount - postRecoveryBaselineCallbacks
                let deltaNonSilent = sysNonSilentCallbacks - postRecoveryBaselineNonSilent
                let deltaPct = deltaCallbacks > 0
                    ? (Double(deltaNonSilent) / Double(deltaCallbacks) * 100.0)
                    : 0
                let degraded = deltaCallbacks > 20
                    && (deltaNonSilent < 5 || (normalizedInputRMS < 0.00005 && deltaPct < 5.0))
                if degraded {
                    postRecoveryDegradedHeartbeats += 1
                }
                DebugLogger.shared.log(
                    .audio,
                    "Post-recovery health: deltaCb=\(deltaCallbacks), deltaNonSilent=\(deltaNonSilent), deltaPct=\(String(format: "%.1f", deltaPct))%, inRMS=\(String(format: "%.5f", normalizedInputRMS)), degraded=\(degraded) (\(postRecoveryDegradedHeartbeats)/\(postRecoveryHeartbeatsRemaining))"
                )
                postRecoveryHeartbeatsRemaining -= 1

                if postRecoveryDegradedHeartbeats >= 2 && !isEscalatingFullRestart && !isSendSuspended {
                    DebugLogger.shared.log(
                        .audio,
                        "Post-recovery health: degraded \(postRecoveryDegradedHeartbeats)/2 heartbeats — escalating to full capture restart"
                    )
                    postRecoveryHeartbeatsRemaining = 0
                    let micWanted = expectsMicAudio
                    let sysWanted = expectsSystemAudio
                    Task { @MainActor [weak self] in
                        guard gate.isOpen else { return }
                        await self?.escalateFullCaptureRestart(
                            microphone: micWanted,
                            systemAudio: sysWanted,
                            reason: "post-recovery silent tap"
                        )
                    }
                } else if postRecoveryHeartbeatsRemaining == 0 {
                    DebugLogger.shared.log(
                        .audio,
                        "Post-recovery health: window cleared (degraded=\(postRecoveryDegradedHeartbeats)/3)"
                    )
                }
            }
        }
        
        // `Data` owns an immutable copy before the preallocated scratch storage is reused.
        let data = Data(bytes: int16Out, count: outputFrames * MemoryLayout<Int16>.size)

        // Ending-grace suspension: drop system audio instead of buffering or sending it.
        guard !isSendSuspended else { return }

        deliverSystemPCM(data, multichannel: mixWithMic, at: CFAbsoluteTimeGetCurrent(), captureStart: resampled.captureStart, callback: directCallback)
    }

    /// The system callback drives stereo while the mic is missing. Never send mono into
    /// the already-open two-channel socket, and never wait indefinitely for a dead mic.
    nonisolated func deliverSystemPCM(_ data: Data, multichannel: Bool, at now: CFAbsoluteTime, captureStart: TimeInterval? = nil, callback: (@Sendable (Data) -> Void)?) {
        guard !data.isEmpty else { return }
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        lastSystemDeliveryAt = now
        guard !isSendSuspended else { return }
        if multichannel {
            data.withUnsafeBytes { raw in
                enqueueGridLocked(raw.bindMemory(to: Int16.self), microphone: false,
                                  captureStart: captureStart ?? now, callback: callback)
            }
            return
        }
        let count = data.count / MemoryLayout<Int16>.size
        sourceLogLock.lock()
        let start = captureStart ?? now
        if sourceEpochHostTime == nil { sourceEpochHostTime = start }
        sourceLog.append(SourceSample(startTime: start, endTime: start + Double(count) / 16000, micEnergy: 0, sysEnergy: 1))
        cumulativeSamplesSent += count
        sourceLogLock.unlock()
        callback?(data)
        onTimedAudioBuffer?(data, captureStart ?? now)
    }
    
    // MARK: - Audio Processing (vDSP accelerated)
    nonisolated(unsafe) private var lastMicLevelUpdate: CFAbsoluteTime = 0

    nonisolated private func processAudioBuffer(_ buffer: AVAudioPCMBuffer, converter: MicrophonePCMConverter, outputFormat: AVAudioFormat, targetRate: Double, captureTime: AVAudioTime, callback: (@Sendable (Data) -> Void)?, gate: AudioCaptureDeliveryGate) {
        let inputStart = captureTime.isHostTimeValid ? AVAudioTime.seconds(forHostTime: captureTime.hostTime)
            : ProcessInfo.processInfo.systemUptime - Double(buffer.frameLength) / buffer.format.sampleRate
        guard let converted = converter.convert(buffer, captureStart: inputStart) else { return }
        let outputBuffer = converted.buffer
        guard let channelData = outputBuffer.int16ChannelData else { return }
        
        let micSamples = Int(outputBuffer.frameLength)
        let micPtr = channelData[0]
        
        // Update mic level with vDSP (throttled to ~20Hz)
        let now = CFAbsoluteTimeGetCurrent()
        
        if now - lastMicLevelUpdate > 0.05 {
            lastMicLevelUpdate = now
            let level = calculateLevelVDSP(buffer)
            runningMicRMS = runningMicRMS * (1 - rmsAlpha) + level * rmsAlpha
            Task { @MainActor [weak self] in
                guard gate.isOpen else { return }
                self?.microphoneLevel = level
            }
        }
        
        micBufferCount += 1
        lastMicBufferAt = now
        if now - lastMicHeartbeat > 10.0 {
            lastMicHeartbeat = now
            let level = calculateLevelVDSP(buffer)
            let ringNow = currentGridSampleCount()
            DebugLogger.shared.log(
                .audio,
                "Mic heartbeat: buffers=\(micBufferCount), level=\(String(format: "%.5f", level)), frames=\(micSamples), timestampMaxUs=\(Int(converter.maximumTimestampDeviation * 1_000_000)), converterResets=\(converter.discontinuityResets), sys(cb=\(sysCallbackCount), nonSilent=\(sysNonSilentCallbacks)), gridQueued=\(ringNow)"
            )
        }
        
        deliverMicrophonePCM(micPtr, count: micSamples, multichannel: expectsMicAudio && expectsSystemAudio, at: now, captureStart: converted.captureStart, callback: callback)
    }

    nonisolated func deliverMicrophonePCM(_ micPtr: UnsafePointer<Int16>, count micSamples: Int, multichannel wantsMultichannel: Bool, at now: CFAbsoluteTime, captureStart: TimeInterval? = nil, callback: (@Sendable (Data) -> Void)?) {
        guard micSamples > 0 else { return }
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        lastMicDeliveryAt = now
        guard !isSendSuspended else { return }
        if wantsMultichannel {
            enqueueGridLocked(UnsafeBufferPointer(start: micPtr, count: micSamples), microphone: true,
                              captureStart: captureStart ?? now, callback: callback)
        } else {
            let start = captureStart ?? now
            sourceLogLock.lock()
            if sourceEpochHostTime == nil { sourceEpochHostTime = start }
            sourceLog.append(SourceSample(startTime: start, endTime: start + Double(micSamples) / 16000,
                                          micEnergy: 1, sysEnergy: 0))
            sourceLogLock.unlock()
            cumulativeSamplesSent += micSamples
            let data = Data(bytes: micPtr, count: micSamples * MemoryLayout<Int16>.size)
            callback?(data)
            onTimedAudioBuffer?(data, captureStart ?? now)
        }
    }
    

    /// RMS level calculation using vDSP (vectorized)
    nonisolated private func calculateLevelVDSP(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        
        var meanSquare: Float = 0
        vDSP_measqv(channelData[0], 1, &meanSquare, vDSP_Length(frames))
        return min(1.0, sqrt(meanSquare))
    }
}

// MARK: - Errors

enum AudioCaptureError: LocalizedError {
    case microphonePermissionDenied
    case inputDeviceUnavailable
    case systemAudioPermissionDenied
    case systemAudioSetupFailed
    case formatCreationFailed
    case converterCreationFailed
    
    var errorDescription: String? {
        switch self {
        case .inputDeviceUnavailable:
            return "The microphone is changing or unavailable. Wait a moment or choose another input."
        case .microphonePermissionDenied:
            return "Microphone permission was denied. Please enable in System Settings."
        case .systemAudioPermissionDenied:
            return "System audio permission is required. Please grant access in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .systemAudioSetupFailed:
            return "Failed to set up system audio capture. Please check System Settings > Privacy & Security."
        case .formatCreationFailed:
            return "Failed to create audio format."
        case .converterCreationFailed:
            return "Failed to create audio converter."
        }
    }
}

/// Serial ownership of blocking HAL/engine calls. A timeout cannot cancel an OS call;
/// quarantine the worker instead of racing another engine against it. Cleanup remains
/// queued and runs if the blocked call eventually returns. No main-thread waits.
final class AudioHardwareExecutor: @unchecked Sendable {
    enum Failure: LocalizedError {
        case unresponsive
        var errorDescription: String? {
            "Audio hardware is not responding. Quit and reopen miniti before recording again. macOS may show audio capture until miniti quits."
        }
    }
    private let queue = DispatchQueue(label: "com.miniti.capture.hardware", qos: .userInitiated)
    private let lock = NSLock()
    private var quarantined = false
    var isQuarantined: Bool { lock.lock(); defer { lock.unlock() }; return quarantined }
    let timeout: TimeInterval
    var onTimeout: (@Sendable () -> Void)?
    private var pending: [UUID: @Sendable () -> Void] = [:]

    init(timeout: TimeInterval = 15) { self.timeout = timeout }

    private func quarantine() {
        lock.lock()
        let first = !quarantined
        quarantined = true
        let waiting = Array(pending.values)
        pending.removeAll()
        lock.unlock()
        waiting.forEach { $0() }
        if first {
            DebugLogger.shared.log(.audio, "Capture hardware operation timed out; worker quarantined until relaunch")
            onTimeout?()
        }
    }

    func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        guard !isQuarantined else { throw Failure.unresponsive }
        return try await withCheckedThrowingContinuation { continuation in
            submit({
                guard !self.isQuarantined else { throw Failure.unresponsive }
                return try operation()
            }, continuation: continuation)
        }
    }

    func cleanup(_ operation: @escaping @Sendable () -> Void) {
        // Cleanup must still run after a timeout; never replace the worker with a competing one.
        submit({ operation() }, continuation: nil)
    }

    private func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                     continuation: CheckedContinuation<T, Error>?) {
        let result = AudioHardwareCompletion(continuation)
        let id = UUID()
        lock.lock()
        if continuation != nil, quarantined {
            lock.unlock()
            result.finish(.failure(Failure.unresponsive))
            return
        }
        if continuation != nil { pending[id] = { result.finish(.failure(Failure.unresponsive)) } }
        lock.unlock()
        queue.async {
            // Queue delay is not hardware execution time. A timed-out running operation
            // fails all queued callers through quarantine, so none can wait indefinitely.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + self.timeout) {
                result.finish(.failure(Failure.unresponsive), beforeResume: { self.quarantine() })
            }
            do { result.finish(.success(try operation())) }
            catch { result.finish(.failure(error)) }
            self.lock.lock()
            self.pending.removeValue(forKey: id)
            self.lock.unlock()
        }
    }
}

private final class AudioHardwareCompletion<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<T, Error>?
    init(_ continuation: CheckedContinuation<T, Error>?) { self.continuation = continuation }
    func finish(_ result: Result<T, Error>, beforeResume: () -> Void = {}) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        beforeResume()
        continuation?.resume(with: result)
    }
}

/// A short DSP-only critical section. Closing it waits for an existing buffer, never
/// for engine start/stop or HAL teardown, and rejects every subsequent stale callback.
final class AudioCaptureDeliveryGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    func close() { lock.lock(); open = false; lock.unlock() }
    func perform(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard open else { return }
        body()
    }
}

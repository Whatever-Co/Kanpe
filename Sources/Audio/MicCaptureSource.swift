import AudioToolbox
import AVFoundation
import os

private let log = Logger(subsystem: "co.whatever.Kanpe", category: "MicCaptureSource")

/// Captures microphone input via AVAudioEngine and forwards raw PCM buffers.
/// `preferredDeviceID` selects a specific input device (nil = system default).
final class MicCaptureSource: AudioCaptureSource {
    var preferredDeviceID: AudioDeviceID?
    var onFailure: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var configChangeObserver: NSObjectProtocol?
    /// engine を触る処理はすべてここで順に行う（start は main 以外から呼ばれ、stop は main から呼ばれる）。
    private let queue = DispatchQueue(label: "co.whatever.Kanpe.mic", qos: .userInitiated)
    /// `stop()` は queue の順番を待たずにこれを立て、再試行中の起動を打ち切る。
    private let stopRequested = OSAllocatedUnfairLock(initialState: false)
    private var pendingRestart: DispatchWorkItem?
    private var hold: (device: AudioDeviceID, proc: AudioDeviceIOProcID)?

    private var reportedFailure = false

    private static let settleTime: TimeInterval = 1
    private static let retryInterval: TimeInterval = 0.3
    private static let retryLimit: TimeInterval = 5
    private static let recoveryInterval: TimeInterval = 3

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        try queue.sync { try startOnQueue(onBuffer: onBuffer) }
    }

    private func startOnQueue(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        self.onBuffer = onBuffer
        // observer は engine.start の前に登録：起動直後のサンプルレート確定など、
        // 早期に発火しうる configuration-change 通知を取りこぼさないため。
        // engine 起動が失敗したら observer も破棄する。
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil, // engine は作り直すたびに変わるので、相手を絞らない
            queue: nil
        ) { [weak self] notification in
            self?.handleConfigurationChange(of: notification.object as? AVAudioEngine)
        }
        do {
            try startEngineWithRetry()
        } catch {
            releaseInputDevice()
            if let observer = configChangeObserver {
                NotificationCenter.default.removeObserver(observer)
                configChangeObserver = nil
            }
            self.onBuffer = nil
            throw error
        }
    }

    func stop() {
        stopRequested.withLock { $0 = true }
        queue.async { [self] in
            pendingRestart?.cancel()
            pendingRestart = nil
            if let observer = configChangeObserver {
                NotificationCenter.default.removeObserver(observer)
                configChangeObserver = nil
            }
            teardownEngine()
            releaseInputDevice()
            onBuffer = nil
        }
    }

    /// Bluetooth マイクは開いた直後に形式が切り替わり、その途中は起動に失敗しうる。落ち着くまで試す。
    private func startEngineWithRetry() throws {
        let deadline = Date().addingTimeInterval(Self.retryLimit)
        while true {
            guard !stopRequested.withLock({ $0 }) else { throw CancellationError() }
            do {
                guard let device = preferredDeviceID ?? Self.defaultInputDevice() else {
                    throw Self.error("入力デバイスが見つからない")
                }
                holdInputDevice(device)
                return try startEngine()
            } catch {
                teardownEngine()
                guard Date() < deadline else { throw error }
                log.warning("start failed, retrying: \(error.localizedDescription, privacy: .public)")
                Thread.sleep(forTimeInterval: Self.retryInterval)
            }
        }
    }

    private func startEngine() throws {
        let engine = AVAudioEngine()
        self.engine = engine

        let input = engine.inputNode
        if let preferredDeviceID {
            try setInputDevice(preferredDeviceID, on: input)
        }

        let hardwareRate = input.inputFormat(forBus: 0).sampleRate
        let format = input.outputFormat(forBus: 0)
        guard hardwareRate > 0, hardwareRate == format.sampleRate else {
            throw Self.error("マイクの形式が定まらない (\(hardwareRate) Hz / \(format.sampleRate) Hz)")
        }
        // この確認の直後に切り替わることもある。その例外は AudioEngineStarter がエラーにする。
        try AudioEngineStarter.start(engine, tapBufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.onBuffer?(buffer)
        }
    }

    private func teardownEngine() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    /// AVAudioEngine stops itself and sends this when audio config changes mid-session (device
    /// switch, sample-rate change, sleep/wake). Restart once the notifications have settled.
    private func handleConfigurationChange(of changed: AVAudioEngine?) {
        queue.async { [weak self] in
            // 作り直す前の engine から遅れて届いた通知では、動いている engine を止めない。
            guard let self, self.onBuffer != nil, let changed, changed === self.engine else { return }
            self.scheduleRestart(after: Self.settleTime)
        }
    }

    private func scheduleRestart(after delay: TimeInterval) {
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        pendingRestart = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restart() {
        pendingRestart = nil
        guard onBuffer != nil else { return }
        teardownEngine()
        do {
            try startEngineWithRetry()
            if reportedFailure {
                reportedFailure = false
                onFailure?("マイクの録音を再開した")
            }
            log.info("restarted after configuration change")
        } catch is CancellationError {
            // stop() が続けて後始末する。
        } catch {
            log.error("restart failed: \(error.localizedDescription, privacy: .public)")
            if !reportedFailure {
                reportedFailure = true
                onFailure?("マイクを再開できない（再試行中）: \(error.localizedDescription)")
            }
            // engine が無いと構成変更の通知も来ないので、マイクが戻るまで自分で試し続ける。
            releaseInputDevice()
            scheduleRestart(after: Self.recoveryInterval)
        }
    }

    // MARK: - 入力デバイスの保持

    /// 空の IOProc で入力デバイスを開いたままにする。engine の作り直しでデバイスが閉じると、AirPods Max の
    /// 形式がまた切り替わるため（AGENTS.md）。失敗しても録音はできるので、ログだけ残す。
    private func holdInputDevice(_ device: AudioDeviceID) {
        guard hold?.device != device else { return }
        releaseInputDevice()
        var proc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, _, _ in }
        guard status == noErr, let proc else {
            log.error("cannot hold input device: \(status, privacy: .public)")
            return
        }
        status = AudioDeviceStart(device, proc)
        guard status == noErr else {
            log.error("cannot start held input device: \(status, privacy: .public)")
            AudioDeviceDestroyIOProcID(device, proc)
            return
        }
        hold = (device, proc)
    }

    private func releaseInputDevice() {
        guard let hold else { return }
        AudioDeviceStop(hold.device, hold.proc)
        AudioDeviceDestroyIOProcID(hold.device, hold.proc)
        self.hold = nil
    }

    private static func defaultInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func error(_ message: String, code: Int = 1) -> NSError {
        NSError(domain: "MicCaptureSource", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func setInputDevice(_ deviceID: AudioDeviceID, on input: AVAudioInputNode) throws {
        guard let unit = input.audioUnit else { return }
        var device = deviceID
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &device,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw Self.error("入力デバイス設定失敗 (\(status))", code: Int(status))
        }
    }
}

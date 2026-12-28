import Foundation
import AVFoundation
import MediaPlayer
import AudioToolbox
import UIKit

@MainActor
final class AlarmAudioManager: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published var forceMaxVolume = true {
        didSet {
            UserDefaults.standard.set(forceMaxVolume, forKey: "pg_force_max_volume")
        }
    }

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sirenBuffer: AVAudioPCMBuffer?
    private var silentBuffer: AVAudioPCMBuffer?
    private var alarmTimer: DispatchSourceTimer?
    private var volumeView: MPVolumeView?
    private var previousVolume: Float?

    init() {
        if UserDefaults.standard.object(forKey: "pg_force_max_volume") != nil {
            forceMaxVolume = UserDefaults.standard.bool(forKey: "pg_force_max_volume")
        } else {
            forceMaxVolume = true
        }
        configureAudioSession()
        installVolumeController()
        setupAudioEngine()
        observeInterruptions()
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            print("[Audio] Failed to configure AVAudioSession: \(error)")
        }
    }

    /// Keeps AVAudioSession alive while Armed using an inaudible low-level buffer.
    func startArmedStandby() {
        stopAlarm(resumeStandby: false)
        configureAudioSession()
        _ = playLoopingBuffer(silentBuffer)
    }

    /// Stops all audio and restores volume when Disarmed or Disconnected.
    func stopAllAudio() {
        stopAlarm(resumeStandby: false)
        playerNode?.stop()
        audioEngine?.pause()
    }

    func startAlarm() {
        guard !isPlaying else { return }
        isPlaying = true

        configureAudioSession()
        if forceMaxVolume {
            setSystemVolume(1.0, savePrevious: true)
        }

        let engineRunning = playLoopingBuffer(sirenBuffer)

        // Repeating main-queue timer fires reliably even when the screen is locked
        alarmTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 0.9)
        timer.setEventHandler { [weak self] in
            guard let self, self.isPlaying else { return }
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            // If iOS blocked AVAudioEngine in the background, repeat the audible alert chime
            if !engineRunning && !(self.audioEngine?.isRunning ?? false) {
                AudioServicesPlayAlertSound(SystemSoundID(1005))
            }
        }
        alarmTimer = timer
        timer.resume()
    }

    func stopAlarm(resumeStandby: Bool = true) {
        if isPlaying {
            isPlaying = false
            alarmTimer?.cancel()
            alarmTimer = nil

            if let prev = previousVolume {
                setSystemVolume(prev, savePrevious: false)
                previousVolume = nil
            }
        }

        if resumeStandby {
            _ = playLoopingBuffer(silentBuffer)
        } else {
            playerNode?.stop()
        }
    }

    // MARK: - Audio Engine Helpers

    @discardableResult
    private func playLoopingBuffer(_ buffer: AVAudioPCMBuffer?) -> Bool {
        if audioEngine == nil || playerNode == nil || sirenBuffer == nil || silentBuffer == nil {
            setupAudioEngine()
        }
        guard let engine = audioEngine, let player = playerNode, let targetBuffer = buffer else {
            return false
        }

        do {
            if !engine.isRunning {
                try engine.start()
            }
            player.stop()
            player.scheduleBuffer(targetBuffer, at: nil, options: .loops, completionHandler: nil)
            player.play()
            return engine.isRunning
        } catch {
            print("[Audio] Engine start failed: \(error)")
            return false
        }
    }

    private func setupAudioEngine() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let sampleRate: Double = 44100.0

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            return
        }

        // 1. Loud Siren Buffer (0.6s alternating 3200 Hz / 2400 Hz)
        let sirenFrames = AVAudioFrameCount(sampleRate * 0.6)
        if let sBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: sirenFrames) {
            sBuf.frameLength = sirenFrames
            if let ch = sBuf.floatChannelData?[0] {
                for i in 0..<Int(sirenFrames) {
                    let t = Double(i) / sampleRate
                    let freq = (t < 0.3) ? 3200.0 : 2400.0
                    ch[i] = Float(sin(2.0 * .pi * freq * t)) * 0.95
                }
            }
            self.sirenBuffer = sBuf
        }

        // 2. Near-Zero Standby Buffer (non-zero 1e-5 prevents iOS from suspending silent streams)
        let silentFrames = AVAudioFrameCount(sampleRate * 1.0)
        if let zBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: silentFrames) {
            zBuf.frameLength = silentFrames
            if let ch = zBuf.floatChannelData?[0] {
                for i in 0..<Int(silentFrames) {
                    ch[i] = (i % 2 == 0) ? 1e-5 : -1e-5
                }
            }
            self.silentBuffer = zBuf
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()

        self.audioEngine = engine
        self.playerNode = player
    }

    // MARK: - System Volume Override

    private func installVolumeController() {
        let view = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        view.alpha = 0.01
        self.volumeView = view

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                  let window = scene.windows.first else { return }
            window.addSubview(view)
        }
    }

    private func setSystemVolume(_ target: Float, savePrevious: Bool) {
        if savePrevious && previousVolume == nil {
            previousVolume = AVAudioSession.sharedInstance().outputVolume
        }
        guard let slider = volumeView?.subviews.first(where: { $0 is UISlider }) as? UISlider else {
            return
        }
        DispatchQueue.main.async {
            slider.value = target
        }
    }

    private func observeInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }

            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .ended {
                    self.configureAudioSession()
                    try? self.audioEngine?.start()
                    self.playerNode?.play()
                }
            }
        }
    }
}
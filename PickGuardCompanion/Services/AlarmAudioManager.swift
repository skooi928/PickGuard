import Foundation
import AVFoundation
import MediaPlayer
import AudioToolbox
import UIKit

@MainActor
final class AlarmAudioManager: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published var forceMaxVolume = true

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var sirenBuffer: AVAudioPCMBuffer?
    private var silentBuffer: AVAudioPCMBuffer?
    private var vibrationTimer: Timer?
    private var volumeView: MPVolumeView?
    private var previousVolume: Float?

    init() {
        configureAudioSession()
        installVolumeController()
        setupAudioEngine()
        observeInterruptions()
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            print("[Audio] Failed to configure AVAudioSession: \(error)")
        }
    }

    /// Keeps AVAudioSession alive in the background while Armed using a 0.0-gain silent loop.
    func startArmedStandby() {
        stopAlarm(resumeStandby: false)
        configureAudioSession()
        playLoopingBuffer(silentBuffer)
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

        playLoopingBuffer(sirenBuffer)

        AudioServicesPlayAlertSound(SystemSoundID(1005))
        vibrationTimer?.invalidate()
        vibrationTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { _ in
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    func stopAlarm(resumeStandby: Bool = true) {
        if isPlaying {
            isPlaying = false
            vibrationTimer?.invalidate()
            vibrationTimer = nil

            if let prev = previousVolume {
                setSystemVolume(prev, savePrevious: false)
                previousVolume = nil
            }
        }

        if resumeStandby {
            playLoopingBuffer(silentBuffer)
        } else {
            playerNode?.stop()
        }
    }

    // MARK: - Audio Engine Helpers

    private func playLoopingBuffer(_ buffer: AVAudioPCMBuffer?) {
        if audioEngine == nil || playerNode == nil || sirenBuffer == nil || silentBuffer == nil {
            setupAudioEngine()
        }
        guard let engine = audioEngine, let player = playerNode, let targetBuffer = buffer else { return }

        do {
            if !engine.isRunning {
                try engine.start()
            }
            player.stop()
            player.scheduleBuffer(targetBuffer, at: nil, options: .loops, completionHandler: nil)
            player.play()
        } catch {
            print("[Audio] Engine start failed: \(error)")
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

        // 2. Zero-Amplitude Silent Standby Buffer (1.0s)
        let silentFrames = AVAudioFrameCount(sampleRate * 1.0)
        if let zBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: silentFrames) {
            zBuf.frameLength = silentFrames
            if let ch = zBuf.floatChannelData?[0] {
                for i in 0..<Int(silentFrames) {
                    ch[i] = 0.0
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

    // MARK: - System Volume Override (Works While Foregrounded)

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
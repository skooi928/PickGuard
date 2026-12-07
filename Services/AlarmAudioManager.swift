import Foundation
import AVFoundation
import MediaPlayer
import AudioToolbox
import UIKit

@MainActor
final class AlarmAudioManager: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published var forceMaxVolume = true

    private var audioPlayer: AVAudioPlayer?
    private var vibrationTimer: Timer?
    private var volumeView: MPVolumeView?
    private var previousVolume: Float?

    init() {
        configureAudioSession()
        installVolumeController()
        prepareSirenPlayer()
        observeInterruptions()
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback bypasses the hardware Silent/Ring switch and allows background audio
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            print("[Audio] Failed to configure AVAudioSession: \(error)")
        }
    }

    func startAlarm() {
        guard !isPlaying else { return }
        isPlaying = true

        configureAudioSession()
        if forceMaxVolume {
            setSystemVolume(1.0, savePrevious: true)
        }

        if audioPlayer == nil {
            prepareSirenPlayer()
        }
        audioPlayer?.currentTime = 0
        audioPlayer?.play()

        // Continuous vibration loop
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        vibrationTimer?.invalidate()
        vibrationTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { _ in
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    func stopAlarm() {
        guard isPlaying else { return }
        isPlaying = false

        audioPlayer?.stop()
        vibrationTimer?.invalidate()
        vibrationTimer = nil

        if let prev = previousVolume {
            setSystemVolume(prev, savePrevious: false)
            previousVolume = nil
        }
    }

    // MARK: - System Volume Override via MPVolumeView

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

    // MARK: - In-Memory PCM WAV Siren Generator

    private func prepareSirenPlayer() {
        let wavData = generateSirenWAV(sampleRate: 44100, durationSeconds: 1.0)
        do {
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1 // Loop indefinitely until stopAlarm()
            player.volume = 1.0
            player.prepareToPlay()
            self.audioPlayer = player
        } catch {
            print("[Audio] Failed to create AVAudioPlayer: \(error)")
        }
    }

    private func generateSirenWAV(sampleRate: Int, durationSeconds: Double) -> Data {
        let totalSamples = Int(Double(sampleRate) * durationSeconds)
        var pcmData = Data(capacity: totalSamples * 2)

        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            // Alternate between 3200 Hz and 2400 Hz every 0.15s (matches ESP32 buzzer cadence)
            let cycle = Int(t / 0.15) % 2
            let freq = (cycle == 0) ? 3200.0 : 2400.0
            let sample = sin(2.0 * .pi * freq * t)
            let intSample = Int16(max(-32767, min(32767, sample * 32767.0)))
            withUnsafeBytes(of: intSample.littleEndian) { pcmData.append(contentsOf: $0) }
        }

        // Standard 44-byte RIFF/WAVE header
        var header = Data()
        let byteRate = UInt32(sampleRate * 2)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        header.append("RIFF".data(using: .ascii)!)
        withUnsafeBytes(of: chunkSize.littleEndian) { header.append(contentsOf: $0) }
        header.append("WAVEfmt ".data(using: .ascii)!)
        withUnsafeBytes(of: UInt32(16).littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { header.append(contentsOf: $0) } // PCM
        withUnsafeBytes(of: UInt16(1).littleEndian) { header.append(contentsOf: $0) } // Mono
        withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(2).littleEndian) { header.append(contentsOf: $0) } // Block align
        withUnsafeBytes(of: UInt16(16).littleEndian) { header.append(contentsOf: $0) } // Bits/sample
        header.append("data".data(using: .ascii)!)
        withUnsafeBytes(of: dataSize.littleEndian) { header.append(contentsOf: $0) }

        return header + pcmData
    }

    private func observeInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let info = notification.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }

            if type == .ended && self.isPlaying {
                self.configureAudioSession()
                self.audioPlayer?.play()
            }
        }
    }
}
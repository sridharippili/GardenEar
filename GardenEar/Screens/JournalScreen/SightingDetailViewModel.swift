import Foundation
import AVFoundation

@MainActor
class SightingDetailViewModel: ObservableObject {
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var audioAvailable = false

    private var audioPlayer: AVAudioPlayer?
    private var timer: Timer?

    /// Saved paths are absolute, but iOS moves the app's container on reinstall
    /// and on some updates. Fall back to the same file name in the current
    /// Documents/recordings folder.
    static func resolveAudioPath(_ stored: String) -> String? {
        guard !stored.isEmpty else { return nil }
        if FileManager.default.fileExists(atPath: stored) { return stored }
        let name = URL(fileURLWithPath: stored).lastPathComponent
        let current = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("recordings")
            .appendingPathComponent(name).path
        return FileManager.default.fileExists(atPath: current) ? current : nil
    }

    func setupAudio(path: String) {
        guard let path = Self.resolveAudioPath(path),
              let player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path)) else {
            audioAvailable = false
            return
        }
        audioPlayer = player
        player.prepareToPlay()
        duration = player.duration
        audioAvailable = true
    }

    func togglePlayback() {
        guard let player = audioPlayer else { return }
        if player.isPlaying {
            player.pause()
            timer?.invalidate()
            isPlaying = false
        } else {
            // Reactivate audio session for playback
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            player.play()
            isPlaying = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let player = self.audioPlayer else { return }
                    self.currentTime = player.currentTime
                    if !player.isPlaying {
                        self.isPlaying = false
                        self.currentTime = 0
                        self.timer?.invalidate()
                    }
                }
            }
        }
    }

    func cleanup() {
        audioPlayer?.stop()
        timer?.invalidate()
        isPlaying = false
    }

    // MARK: - All detections parsed from raw JSON

    struct ParsedDetection: Identifiable {
        let id = UUID()
        let species: String
        let scientificName: String
        let confidence: Double
    }

    func parseDetections(rawResponse: String, primarySpecies: String, primaryConfidence: Double) -> [ParsedDetection] {
        guard let data = rawResponse.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let allArray = json["all_detections"] as? [[String: Any]],
              !allArray.isEmpty else {
            // Fall back to single entry
            return [ParsedDetection(species: primarySpecies,
                                    scientificName: "",
                                    confidence: primaryConfidence)]
        }
        return allArray.compactMap { item in
            guard let species = item["species"] as? String,
                  let conf   = item["confidence"] as? Double else { return nil }
            let sci = item["scientific_name"] as? String ?? ""
            return ParsedDetection(species: species, scientificName: sci, confidence: conf)
        }
    }
}

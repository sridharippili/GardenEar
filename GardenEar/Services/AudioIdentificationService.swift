import Foundation

// MARK: - Confidence

/// Some providers (NatureLM) name a species without a real confidence score.
/// Those results store `Confidence.unscored` instead of a made-up percentage.
enum Confidence {
    static let unscored: Double = -1

    static func isScored(_ value: Double) -> Bool { value >= 0 }

    /// "87%", or "AI match" for results without a real score.
    static func label(_ value: Double) -> String {
        isScored(value) ? "\(Int((value * 100).rounded()))%" : "AI match"
    }
}

// MARK: - Detected species (single candidate from the server)

/// How much to trust a detection; drives grouping and default selection.
enum DetectionTier: Int, Comparable {
    /// Strong, repeated evidence (or two models agree). Ticked by default.
    case confident
    /// Weaker or single-source evidence. Shown, but not ticked.
    case possible
    /// Heard, but the location model doesn't expect it here this week.
    /// Not ticked; saved ones are flagged "Unusual here".
    case notExpected

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

struct DetectedSpecies: Identifiable {
    let id = UUID()
    let species: String
    let scientificName: String
    let confidence: Double
    var isSelected: Bool
    var tier: DetectionTier

    init(species: String,
         scientificName: String = "",
         confidence: Double,
         isSelected: Bool? = nil,
         tier: DetectionTier = .confident) {
        self.species = species
        self.scientificName = scientificName
        self.confidence = confidence
        self.tier = tier
        self.isSelected = isSelected ?? (tier == .confident)
    }
}

// MARK: - Shared result type

struct IdentificationResult {
    let species: String
    let lifeStage: String
    let callType: String
    let confidence: Double
    let rawResponse: String
    let providerName: String
    let allDetections: [DetectedSpecies]
}

// MARK: - Provider protocol

protocol AudioIdentificationProvider {
    var name: String { get }
    func identify(audioURL: URL) async throws -> IdentificationResult
}

// MARK: - Shared error type

enum AppError: LocalizedError {
    case message(String)
    case offlineNoModel
    /// Species were heard, but the location model says they don't occur here this
    /// week. Carries the result so the user can still save it for review.
    case unexpectedAtLocation(IdentificationResult)

    var errorDescription: String? {
        switch self {
        case .message(let m):  return m
        case .offlineNoModel:  return "You're offline and no local model is downloaded."
        case .unexpectedAtLocation(let r):
            return r.allDetections.count > 1
                ? "Heard \(r.allDetections.count) species, including something like a \(r.species), but none are expected at your location at this time of year."
                : "Heard something like a \(r.species), but it isn't expected at your location at this time of year."
        }
    }

    /// Marker stored in `rawResponse` for sightings saved despite the location check.
    static let unusualKey = "unusual_for_location"

    /// Adds `unusual_for_location: true` to a JSON raw response.
    static func markUnusual(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return raw }
        json[unusualKey] = true
        guard let out = try? JSONSerialization.data(withJSONObject: json, options: .prettyPrinted),
              let s = String(data: out, encoding: .utf8) else { return raw }
        return s
    }

    var isOfflineError: Bool {
        if case .offlineNoModel = self { return true }
        return false
    }
}

// MARK: - Main service

struct AudioIdentificationService {

    /// Priority:
    ///   1. Online  → NatureLMProvider (router → Kaggle/Colab)
    ///   2. Offline + local model  → BirdNETLocalProvider
    ///   3. Offline + no model     → throw offlineNoModel
    @MainActor
    static var provider: AudioIdentificationProvider {
        let isOnline = NetworkMonitor.shared.isConnected
        let hasLocalModel = OfflineModelManager.shared.isBirdNetDownloaded
        if isOnline {
            return NatureLMProvider()
        } else if hasLocalModel {
            return BirdNETLocalProvider()
        } else {
            return BirdNETProvider() // falls back gracefully
        }
    }

    static func identify(audioURL: URL) async throws -> IdentificationResult {
        let p = await MainActor.run { provider }
        return try await p.identify(audioURL: audioURL)
    }

    static func testConnection() async {
        let p = await MainActor.run { provider }
        print("[GardenEar] Using provider: \(p.name)")
    }
}

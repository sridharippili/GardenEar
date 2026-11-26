import Foundation

struct Sighting: Identifiable, Codable {
    var id: String
    var speciesName: String
    var lifeStage: String
    var callType: String
    var rawResponse: String
    var audioPath: String
    var latitude: Double?
    var longitude: Double?
    var recordedAt: Date
    var confidence: Double = 0.0
    var providerName: String = ""

    /// Saved even though the location model didn't expect this species here
    /// at that time of year, so worth reviewing the recording.
    var isUnusualForLocation: Bool {
        guard let data = rawResponse.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return json[AppError.unusualKey] as? Bool ?? false
    }
}

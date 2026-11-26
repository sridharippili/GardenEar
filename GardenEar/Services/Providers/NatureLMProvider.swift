import Foundation

struct NatureLMProvider: AudioIdentificationProvider {

    var name: String { "NatureLM-audio" }

    private let routerURL = "https://gardenear-router.onrender.com"

    func identify(audioURL: URL) async throws -> IdentificationResult {
        // Check connectivity
        let isOnline = await MainActor.run { NetworkMonitor.shared.isConnected }
        guard isOnline else {
            throw AppError.offlineNoModel
        }

        // Check router has active providers
        if let healthURL = URL(string: "\(routerURL)/health"),
           let (healthData, _) = try? await URLSession.shared.data(from: healthURL),
           let json = try? JSONSerialization.jsonObject(with: healthData) as? [String: Any],
           let providers = json["active_providers"] as? [String],
           providers.isEmpty {
            throw AppError.message("NatureLM is not running. Start Kaggle notebook first.")
        }

        // Decode locally: reject silence before uploading, and send only the
        // loudest 10 s — the notebook analyses just the first 10 s it receives,
        // and long uploads exceed the router's ~30 s time limit.
        let samples = try BirdNETLocalProvider.decodeAudio(url: audioURL)
        guard Self.loudestSecondRMS(samples) >= Self.silenceRMS else {
            throw AppError.message(
                "No sound detected in this recording. Try again closer to the sound."
            )
        }
        let clip = Self.loudestWindow(samples, seconds: Self.uploadSeconds)

        // Location filter runs in parallel with the upload (it may wait for GPS)
        let filterTask = Task { await BirdNETLocalProvider.makeLocationFilter() }

        // Cross-check with on-device BirdNET when it's downloaded: it scores the
        // whole recording, gives real confidences, and catches other species.
        let hasBirdNET = await MainActor.run { OfflineModelManager.shared.birdNetModelURL != nil }
        let crossCheck: Task<BirdNETLocalProvider.Analysis?, Never>? = hasBirdNET
            ? Task { try? await BirdNETLocalProvider.analyze(samples: samples) }
            : nil

        // Build multipart request
        let audioData = Self.wavData(clip.samples, sampleRate: BirdNETLocalProvider.sampleRate)
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"audio\"; filename=\"clip.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var components = URLComponents(string: "\(routerURL)/identify")!
        components.queryItems = [
            URLQueryItem(
                name: "query",
                value: "What is the common name of the bird species in this audio? Answer:"
            )
        ]
        guard let url = components.url else {
            throw AppError.message("Invalid router URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 60

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let urlError as URLError
            where urlError.code == .notConnectedToInternet
               || urlError.code == .networkConnectionLost {
            throw AppError.offlineNoModel
        } catch let urlError as URLError
            where urlError.code == .timedOut
               || urlError.code == .cannotConnectToHost {
            throw AppError.message("NatureLM timed out. Try again.")
        }

        let http = response as! HTTPURLResponse
        let rawBody = String(data: data, encoding: .utf8) ?? "unreadable"

        print("[NatureLM] Status: \(http.statusCode)")
        print("[NatureLM] Body: \(rawBody)")

        guard http.statusCode == 200 else {
            throw AppError.message("NatureLM error \(http.statusCode). Try again.")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.message("Could not parse NatureLM response.")
        }

        // Parse result — format is "#0.00s - 10.00s#: Laughing Kookaburra\n"
        let rawResult = json["result"] as? String ?? ""
        let via = json["via"] as? String ?? "naturelm"

        // Strip the "#0.00s - 10.00s#: " timestamp prefix, keep only the common name
        var species = rawResult
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespaces)
        if let tsRange = species.range(of: #"^#[^#]+#:\s*"#, options: .regularExpression) {
            // Matched "#...#: " at the start — drop it
            species = String(species[tsRange.upperBound...])
                .trimmingCharacters(in: .whitespaces)
        } else if let colonRange = species.range(of: ": ") {
            // Fallback: strip anything before the first ": "
            species = String(species[colonRange.upperBound...])
                .trimmingCharacters(in: .whitespaces)
        }

        let natureName: String? = Self.isRealSpeciesName(species) ? species : nil
        let filter = await filterTask.value
        let birdnet = await crossCheck?.value

        let merged = Self.merge(natureName: natureName, birdnet: birdnet, filter: filter)
        guard !merged.isEmpty else {
            throw AppError.message(
                "No species detected. Try recording closer to the sound, for at least 3 seconds."
            )
        }

        // Store a clean summary; the server's own list contains junk entries
        // ("no", "Human Voice") with rank-based scores that aren't real confidences.
        var summary: [String: Any] = [
            "all_detections": merged.map { d -> [String: Any] in
                ["species": d.species, "scientific_name": d.scientificName,
                 "confidence": d.confidence, "tier": String(describing: d.tier)]
            },
            "provider": name,
            "via": via,
            "naturelm_answer": natureName ?? NSNull(),
            "birdnet_cross_check": birdnet != nil,
            "segment_start_s": clip.start,
            "segment_seconds": Double(clip.samples.count) / Double(BirdNETLocalProvider.sampleRate),
            "server_response": rawBody
        ]
        if let f = filter {
            summary["location_filter"] = ["latitude": f.latitude, "longitude": f.longitude, "week": f.week]
        }
        let rawSummary = (try? JSONSerialization.data(withJSONObject: summary, options: .prettyPrinted))
            .flatMap { String(data: $0, encoding: .utf8) } ?? rawBody

        let providerName = birdnet != nil ? "\(name) + BirdNET via \(via)" : "\(name) via \(via)"
        guard let top = merged.first(where: { $0.tier != .notExpected }) else {
            let heard = merged[0]
            throw AppError.unexpectedAtLocation(IdentificationResult(
                species: heard.species, lifeStage: "Unknown", callType: "Unknown",
                confidence: heard.confidence, rawResponse: AppError.markUnusual(rawSummary),
                providerName: providerName, allDetections: merged))
        }
        return IdentificationResult(
            species: top.species,
            lifeStage: "Unknown",
            callType: "Unknown",
            confidence: top.confidence,
            rawResponse: rawSummary,
            providerName: providerName,
            allDetections: merged
        )
    }

    /// Combines NatureLM's single answer with BirdNET's tiered list.
    /// - Both agree → Confident, with BirdNET's real score.
    /// - NatureLM only, BirdNET available but didn't hear it → Possible (unscored).
    /// - NatureLM only, no BirdNET to check against → Confident (unscored), as before.
    /// - NatureLM's species not expected here → Not expected.
    /// BirdNET's other detections keep their own tiers.
    static func merge(natureName: String?,
                      birdnet: BirdNETLocalProvider.Analysis?,
                      filter: BirdNETLocalProvider.LocationFilter?) -> [DetectedSpecies] {
        var list = birdnet?.species ?? []

        if let rawName = natureName {
            let name = canonicalName(rawName)
            let key = name.lowercased()
            if let i = list.firstIndex(where: {
                $0.species.lowercased() == key || $0.scientificName.lowercased() == key
            }) {
                let match = list.remove(at: i)
                let tier: DetectionTier = match.tier == .notExpected ? .notExpected : .confident
                list.insert(DetectedSpecies(species: match.species,
                                            scientificName: match.scientificName,
                                            confidence: match.confidence, tier: tier), at: 0)
            } else {
                var scientific = ""
                var expected = true
                if let f = filter, let index = f.index(ofSpecies: name) {
                    scientific = f.labels[index].scientific
                    expected = f.allows(index)
                }
                let tier: DetectionTier = !expected ? .notExpected
                    : (birdnet == nil ? .confident : .possible)
                list.append(DetectedSpecies(species: name, scientificName: scientific,
                                            confidence: Confidence.unscored, tier: tier))
            }
        }
        // Stable sort by tier keeps NatureLM's agreed answer first among Confident.
        return list.enumerated()
            .sorted { ($0.element.tier, $0.offset) < ($1.element.tier, $1.offset) }
            .map(\.element)
    }

    /// NatureLM and BirdNET sometimes use different common names for the same
    /// species (taxonomy updates). Map NatureLM's name to BirdNET's label.
    static let nameAliases: [String: String] = [
        "atlantic canary": "Island Canary",
        "common canary": "Island Canary",
        "domestic canary": "Island Canary",
        "eurasian blackbird": "Eurasian Blackbird",
        "common blackbird": "Eurasian Blackbird",
        "rock dove": "Rock Pigeon",
        "feral pigeon": "Rock Pigeon",
        "mew gull": "Common Gull",
        "gray jay": "Canada Jay",
    ]

    static func canonicalName(_ name: String) -> String {
        nameAliases[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? name
    }

    // MARK: - Audio helpers

    static let uploadSeconds = 10
    /// Loudest 1 s below this RMS (about −60 dBFS) is treated as silence.
    static let silenceRMS: Float = 0.001

    private static func rms(_ slice: ArraySlice<Float>) -> Float {
        guard !slice.isEmpty else { return 0 }
        return sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count))
    }

    static func loudestSecondRMS(_ samples: [Float]) -> Float {
        let sr = BirdNETLocalProvider.sampleRate
        return stride(from: 0, to: max(samples.count, 1), by: sr)
            .map { rms(samples[$0..<min($0 + sr, samples.count)]) }
            .max() ?? 0
    }

    /// The `seconds`-long stretch with the most energy (1 s steps), or the
    /// whole recording if it's shorter.
    static func loudestWindow(_ samples: [Float], seconds: Int) -> (start: Double, samples: [Float]) {
        let sr = BirdNETLocalProvider.sampleRate
        let length = seconds * sr
        guard samples.count > length else { return (0, samples) }
        var best = 0
        var bestEnergy: Float = -1
        for start in stride(from: 0, through: samples.count - length, by: sr) {
            let energy = samples[start..<start + length].reduce(0) { $0 + $1 * $1 }
            if energy > bestEnergy { bestEnergy = energy; best = start }
        }
        return (Double(best) / Double(sr), Array(samples[best..<best + length]))
    }

    /// 16-bit mono PCM WAV.
    static func wavData(_ samples: [Float], sampleRate: Int) -> Data {
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            var v = Int16(max(-1, min(1, s)) * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &v) { pcm.append(contentsOf: $0) }
        }
        func u32(_ x: Int) -> Data { withUnsafeBytes(of: UInt32(x).littleEndian) { Data($0) } }
        func u16(_ x: Int) -> Data { withUnsafeBytes(of: UInt16(x).littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8); d += u32(36 + pcm.count); d += Data("WAVE".utf8)
        d += Data("fmt ".utf8); d += u32(16); d += u16(1); d += u16(1)
        d += u32(sampleRate); d += u32(sampleRate * 2); d += u16(2); d += u16(16)
        d += Data("data".utf8); d += u32(pcm.count); d += pcm
        return d
    }

    /// NatureLM sometimes answers with a non-name ("no", "bird", "Human Voice").
    static func isRealSpeciesName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let junk: Set<String> = ["", "no", "yes", "none", "unknown", "bird", "birds",
                                 "human voice", "human", "noise", "silence", "n/a"]
        return n.count > 2 && !junk.contains(n) && n.rangeOfCharacter(from: .letters) != nil
    }
}

import Foundation
import AVFoundation
import CoreLocation
import TensorFlowLite


/// On-device BirdNET inference using the downloaded TFLite model.
///
/// Audio pipeline:
///   1. Decode the whole file → 48 kHz mono float32
///   2. Slide a 3 s window across it (1.5 s hop) — BirdNET's fixed input size
///   3. Skip near-silent windows, score the rest with BirdNET
///   4. Combine evidence per species across windows (best score + repeat count)
///   5. Drop species the location model says don't occur here this week
///
/// Requires TensorFlowLiteSwift pod (pod 'TensorFlowLiteSwift', '~> 2.14.0').
struct BirdNETLocalProvider: AudioIdentificationProvider {

    // MARK: - Tuning

    static let sampleRate     = 48_000
    static let windowSamples  = 144_000          // 3 s — BirdNET's input size
    static let hopSamples     = 72_000           // 1.5 s → 50 % overlap
    static let maxSeconds     = 60               // cap work on very long files

    /// A species is reported if it reaches `confirmConfidence` in at least
    /// `minConfirmWindows` windows, or `singleWindowConfidence` in any one window.
    /// Scoring many windows gives many chances for a one-off false match from a
    /// similar-sounding relative; with 50 % overlap a real call normally lands in
    /// two neighbouring windows, while a single very strong window still counts.
    static let confirmConfidence: Float = 0.5
    static let minConfirmWindows = 2
    static let singleWindowConfidence: Float = 0.8

    /// Windows quieter than this (absolute RMS) or than this fraction of the
    /// loudest window are treated as silence and not scored.
    static let silenceFloorRMS: Float = 0.0003
    static let relativeSilenceRMS: Float = 0.05

    /// Species whose location-model score is below this are dropped
    /// (BirdNET-Analyzer's default LOCATION_FILTER_THRESHOLD).
    static let locationThreshold: Float = 0.03
    /// How long to wait for a GPS fix before identifying without the filter.
    static let locationTimeout: UInt64 = 5_000_000_000

    var name: String { "BirdNET (offline)" }

    /// Species below the confident rule but with a best score at least this
    /// high are listed as "Possible" (not ticked).
    static let possibleConfidence: Float = 0.3
    static let maxPossible = 5

    // MARK: - Entry point

    func identify(audioURL: URL) async throws -> IdentificationResult {
        let analysis = try await Self.analyze(samples: Self.decodeAudio(url: audioURL))
        return try analysis.result(providerName: name)
    }

    /// Everything BirdNET found in a recording, already split into tiers.
    struct Analysis {
        /// Sorted: confident, then possible, then not expected; by score within each.
        let species: [DetectedSpecies]
        let filter: LocationFilter?
        let rawResponse: String

        var expected: [DetectedSpecies] { species.filter { $0.tier != .notExpected } }

        func result(providerName: String) throws -> IdentificationResult {
            guard let top = expected.first else {
                if let heard = species.first {
                    throw AppError.unexpectedAtLocation(IdentificationResult(
                        species: heard.species, lifeStage: "Unknown", callType: "Unknown",
                        confidence: heard.confidence,
                        rawResponse: AppError.markUnusual(rawResponse),
                        providerName: providerName, allDetections: species))
                }
                throw AppError.message(
                    "No species detected. Try recording closer to the sound, for at least 3 seconds."
                )
            }
            return IdentificationResult(
                species: top.species, lifeStage: "Unknown", callType: "Unknown",
                confidence: top.confidence, rawResponse: rawResponse,
                providerName: providerName, allDetections: species)
        }
    }

    /// Runs BirdNET over 48 kHz mono samples and applies the location filter.
    static func analyze(samples: [Float]) async throws -> Analysis {
        // Fetch model path on main actor (OfflineModelManager is @MainActor)
        guard let modelPath = await MainActor.run(body: {
            OfflineModelManager.shared.birdNetModelURL?.path
        }) else {
            throw AppError.message(
                "BirdNET model not found. Please download it in Settings → Offline Models."
            )
        }

        let provider   = BirdNETLocalProvider()
        let windows    = provider.makeWindows(samples)
        let labels     = loadLabels()
        let perWindow  = try provider.scoreWindows(windows, modelPath: modelPath)
        let candidates = provider.combine(perWindow: perWindow, labels: labels)
        let filter     = await makeLocationFilter()

        // Confident + expected → Confident; weak + expected → Possible (top few);
        // confident + not expected → Not expected here; weak + not expected → dropped.
        var confident: [Detection] = [], possible: [Detection] = [], notExpected: [Detection] = []
        for d in candidates {
            let here = filter?.allows(d.index) ?? true
            switch (d.confident, here) {
            case (true, true):   confident.append(d)
            case (false, true):  possible.append(d)
            case (true, false):  notExpected.append(d)
            case (false, false): break
            }
        }
        possible = Array(possible.prefix(maxPossible))

        #if DEBUG
        let secs = String(format: "%.1f", Double(samples.count) / Double(sampleRate))
        print("[BirdNET] audio=\(secs)s windows=\(windows.count) scored=\(perWindow.count) labels=\(labels.count)")
        for w in perWindow {
            let top = w.scores.enumerated().filter { $0.element >= 0.2 }.sorted { $0.element > $1.element }
                .map { "\($0.offset < labels.count ? labels[$0.offset].common : "#\($0.offset)")=\(String(format: "%.2f", $0.element))" }
            print("[BirdNET]   \(String(format: "%5.1f", w.start))s rms=\(String(format: "%.4f", w.rms)) \(top)")
        }
        if let f = filter {
            print("[BirdNET] location lat=\(String(format: "%.2f", f.latitude)) lon=\(String(format: "%.2f", f.longitude)) week=\(f.week)")
        } else {
            print("[BirdNET] location filter off (no location or no model)")
        }
        func fmt(_ ds: [Detection]) -> [String] { ds.map { "\($0.common) \(String(format: "%.2f", $0.confidence)) x\($0.windows)" } }
        print("[BirdNET] confident=\(fmt(confident)) possible=\(fmt(possible)) notExpected=\(fmt(notExpected))")
        #endif

        func detected(_ ds: [Detection], _ tier: DetectionTier) -> [DetectedSpecies] {
            ds.map { DetectedSpecies(species: $0.common, scientificName: $0.scientific,
                                     confidence: $0.confidence, tier: tier) }
        }
        let species = detected(confident, .confident) + detected(possible, .possible)
                    + detected(notExpected, .notExpected)
        return Analysis(
            species: species,
            filter: filter,
            rawResponse: provider.buildRawResponse(confident: confident, possible: possible,
                                                   notExpected: notExpected, filter: filter))
    }

    // MARK: - Audio decoding

    /// Decodes any audio file to 48 kHz · mono · float32 (whole file, capped at `maxSeconds`).
    static func decodeAudio(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)

        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: 1,
            interleaved: false
        )!

        guard let converter = AVAudioConverter(
            from: file.processingFormat, to: targetFormat
        ) else {
            throw AppError.message(
                "Could not create audio converter (unsupported source format)."
            )
        }

        let srcRate   = file.processingFormat.sampleRate
        let maxFrames = AVAudioFramePosition(srcRate * Double(Self.maxSeconds))
        let srcFrames = AVAudioFrameCount(min(file.length, maxFrames))

        guard let srcBuffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: max(srcFrames, 1)
        ) else {
            throw AppError.message("Could not allocate audio buffer.")
        }
        try file.read(into: srcBuffer, frameCount: srcFrames)

        let ratio     = Double(Self.sampleRate) / srcRate
        let dstFrames = AVAudioFrameCount(Double(srcBuffer.frameLength) * ratio) + 4_096
        guard let dstBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat, frameCapacity: dstFrames
        ) else {
            throw AppError.message("Could not allocate resampled audio buffer.")
        }

        var conversionError: NSError?
        let inputConsumed = AtomicBool(false)   // guard against repeated callback
        converter.convert(to: dstBuffer, error: &conversionError) { _, outStatus in
            if inputConsumed.value {
                // End of stream (not .noDataNow) so the resampler flushes its tail
                outStatus.pointee = .endOfStream
                return nil
            }
            inputConsumed.value = true
            outStatus.pointee   = .haveData
            return srcBuffer
        }

        if let err = conversionError {
            throw AppError.message("Audio resampling failed: \(err.localizedDescription)")
        }

        guard let channelData = dstBuffer.floatChannelData?[0] else {
            throw AppError.message("Could not read float audio channel data.")
        }

        return Array(UnsafeBufferPointer(start: channelData, count: Int(dstBuffer.frameLength)))
    }

    // MARK: - Windowing

    private struct Window {
        let start: Double      // seconds from the start of the recording
        let samples: [Float]   // exactly `windowSamples` long
        let rms: Float
    }

    /// Splits audio into 3 s windows with a 1.5 s hop. The last window is
    /// zero-padded; a recording shorter than 3 s becomes one padded window.
    private func makeWindows(_ samples: [Float]) -> [Window] {
        var windows: [Window] = []
        var start = 0
        repeat {
            let end = min(start + Self.windowSamples, samples.count)
            var chunk = start < end ? Array(samples[start..<end]) : []
            // Skip a trailing sliver that is mostly padding (< 1 s of real audio)
            if !windows.isEmpty && chunk.count < Self.sampleRate { break }
            if chunk.count < Self.windowSamples {
                chunk += Array(repeating: 0, count: Self.windowSamples - chunk.count)
            }
            let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count))
            windows.append(Window(start: Double(start) / Double(Self.sampleRate),
                                  samples: chunk, rms: rms))
            start += Self.hopSamples
        } while start + Self.windowSamples <= samples.count + Self.hopSamples

        return windows
    }

    // MARK: - Inference

    private struct WindowScores {
        let start: Double
        let rms: Float
        let scores: [Float]
    }

    /// Scores every non-silent window with one reused interpreter.
    /// The model outputs logits; BirdNET applies a sigmoid (sensitivity 1.0).
    private func scoreWindows(_ windows: [Window], modelPath: String) throws -> [WindowScores] {
        let loudest   = windows.map(\.rms).max() ?? 0
        let threshold = max(Self.silenceFloorRMS, loudest * Self.relativeSilenceRMS)
        let audible   = windows.filter { $0.rms >= threshold }
        guard !audible.isEmpty else { return [] }

        do {
            let interpreter = try Interpreter(modelPath: modelPath)
            try interpreter.resizeInput(at: 0, to: Tensor.Shape([1, Self.windowSamples]))
            try interpreter.allocateTensors()

            return try audible.map { window in
                let input = window.samples.withUnsafeBufferPointer { Data(buffer: $0) }
                try interpreter.copy(input, toInputAt: 0)
                try interpreter.invoke()
                let logits: [Float] = try interpreter.output(at: 0).data.withUnsafeBytes {
                    Array($0.bindMemory(to: Float.self))
                }
                let scores = logits.map { 1 / (1 + exp(-max(-15, min(15, $0)))) }
                return WindowScores(start: window.start, rms: window.rms, scores: scores)
            }
        } catch {
            throw AppError.message("BirdNET inference failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Labels

    struct LabelEntry {
        let common: String
        let scientific: String
    }

    /// Loads BirdNET_GLOBAL_6K_V2.4_Labels.txt from the app bundle.
    /// Each line format: "Genus species_Common Name"
    static func loadLabels() -> [LabelEntry] {
        guard
            let url     = Bundle.main.url(forResource: "BirdNET_GLOBAL_6K_V2.4_Labels",
                                           withExtension: "txt"),
            let content = try? String(contentsOf: url, encoding: .utf8)
        else {
            print("[BirdNET] ⚠️ Labels file not found in app bundle.")
            return []
        }

        return content
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .map { line in
                // Split on the FIRST underscore only
                if let idx = line.firstIndex(of: "_") {
                    return LabelEntry(
                        common:     String(line[line.index(after: idx)...]),
                        scientific: String(line[..<idx])
                    )
                }
                return LabelEntry(common: line, scientific: "")
            }
    }

    // MARK: - Combining evidence

    private struct Detection {
        let index: Int           // class index in the model / labels file
        let common: String
        let scientific: String
        let confidence: Double   // best score in any window
        let windows: Int         // windows scoring ≥ confirmConfidence
        let firstHeard: Double   // seconds into the recording
        let confident: Bool      // meets the confident rule (else only "possible")
    }

    /// Keeps a species if it scores ≥ `confirmConfidence` in at least
    /// `minConfirmWindows` windows, or ≥ `singleWindowConfidence` in any window.
    private func combine(perWindow: [WindowScores], labels: [LabelEntry]) -> [Detection] {
        guard !labels.isEmpty, let classCount = perWindow.first?.scores.count else { return [] }

        var detections: [Detection] = []
        for i in 0..<min(classCount, labels.count) {
            var best: Float = 0
            var support = 0
            var firstHeard = Double.infinity
            for w in perWindow {
                let s = w.scores[i]
                best = max(best, s)
                if s >= Self.confirmConfidence {
                    support += 1
                    firstHeard = min(firstHeard, w.start)
                }
            }
            let confident = support >= Self.minConfirmWindows || best >= Self.singleWindowConfidence
            guard confident || best >= Self.possibleConfidence else { continue }
            detections.append(Detection(
                index:      i,
                common:     labels[i].common,
                scientific: labels[i].scientific,
                confidence: Double(best),
                windows:    support,
                firstHeard: firstHeard,
                confident:  confident
            ))
        }
        return detections.sorted { $0.confidence > $1.confidence }
    }

    // MARK: - Location filter

    struct LocationFilter {
        let latitude: Double
        let longitude: Double
        let week: Int
        let scores: [Float]          // location-model score per class
        let exempt: Set<Int>         // non-animal classes (Engine, Dog, Human vocal…)
        let labels: [LabelEntry]

        func allows(_ index: Int) -> Bool {
            guard index < scores.count else { return true }
            return exempt.contains(index) || scores[index] >= BirdNETLocalProvider.locationThreshold
        }

        /// Finds a species by common or scientific name (case-insensitive).
        func index(ofSpecies name: String) -> Int? {
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return nil }
            return labels.firstIndex {
                $0.common.lowercased() == key || $0.scientific.lowercased() == key
            }
        }
    }

    /// Builds the filter from the device location and today's date.
    /// Returns nil (no filtering) if location or the location model is unavailable.
    static func makeLocationFilter() async -> LocationFilter? {
        guard let modelPath = await MainActor.run(body: {
            OfflineModelManager.shared.locationModelURL?.path
        }) else { return nil }
        guard let location = await currentLocation() else { return nil }

        let lat  = location.coordinate.latitude
        let lon  = location.coordinate.longitude
        let week = birdNETWeek(for: Date())

        do {
            let interpreter = try Interpreter(modelPath: modelPath)
            try interpreter.allocateTensors()
            let input: [Float] = [Float(lat), Float(lon), Float(week)]
            try interpreter.copy(input.withUnsafeBufferPointer { Data(buffer: $0) }, toInputAt: 0)
            try interpreter.invoke()
            let scores: [Float] = try interpreter.output(at: 0).data.withUnsafeBytes {
                Array($0.bindMemory(to: Float.self))
            }
            let labels = loadLabels()
            let exempt = Set(labels.indices.filter { !labels[$0].scientific.contains(" ") })
            return LocationFilter(latitude: lat, longitude: lon, week: week,
                                  scores: scores, exempt: exempt, labels: labels)
        } catch {
            print("[BirdNET] Location model failed: \(error)")
            return nil
        }
    }

    /// BirdNET splits the year into 48 "weeks": four per month.
    static func birdNETWeek(for date: Date) -> Int {
        let c = Calendar(identifier: .gregorian).dateComponents([.month, .day], from: date)
        let month = c.month ?? 1, day = c.day ?? 1
        return (month - 1) * 4 + min(4, (day - 1) / 7 + 1)
    }

    /// A fresh one-shot fix (with a timeout); if that fails, the last fix from
    /// the past day. Older fixes are ignored so travel doesn't apply the wrong region.
    private static func currentLocation() async -> CLLocation? {
        if let fresh = await freshLocation() { return fresh }
        if let last = await MainActor.run(body: { LocationService.shared.lastLocation }),
           last.timestamp.timeIntervalSinceNow > -86_400 {
            return last
        }
        return nil
    }

    private static func freshLocation() async -> CLLocation? {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce()
            Task { @MainActor in
                let location = await LocationService.shared.requestOneTimeLocation()
                if once.claim() { continuation.resume(returning: location) }
            }
            Task {
                try? await Task.sleep(nanoseconds: Self.locationTimeout)
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    // MARK: - Raw response JSON

    private func buildRawResponse(confident: [Detection], possible: [Detection],
                                      notExpected: [Detection], filter: LocationFilter?) -> String {
        func items(_ ds: [Detection], _ tier: String) -> [[String: Any]] {
            ds.map {
                ["species": $0.common, "scientific_name": $0.scientific,
                 "confidence": $0.confidence, "windows": $0.windows,
                 "first_heard_s": $0.firstHeard.isFinite ? $0.firstHeard : NSNull(),
                 "tier": tier]
            }
        }
        let all = items(confident, "confident") + items(possible, "possible") + items(notExpected, "not_expected")
        let dropped = notExpected
        let wrapper: [String: Any] = [
            "all_detections": all,
            "provider":       name,
            "offline":        true,
            "location_filter": filter.map { f -> [String: Any] in
                ["latitude": f.latitude, "longitude": f.longitude, "week": f.week,
                 "dropped": dropped.map(\.common)]
            } ?? NSNull()
        ]
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: wrapper, options: .prettyPrinted
            ),
            let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }
}

// MARK: - Thread-safe bool helper (avoids data race in AVAudioConverter callback)

private final class AtomicBool: @unchecked Sendable {
    var value: Bool
    init(_ v: Bool) { value = v }
}

/// Lets exactly one of several racing tasks resume a continuation.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

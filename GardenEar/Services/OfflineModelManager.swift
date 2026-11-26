//
//  OfflineModelManager.swift
//  GardenEar
//
//  Created by Sridhar Ippili on 4/17/26.
//

import Foundation
import Combine

enum ModelDownloadState {
  case notDownloaded
  case downloading(progress: Double)
  case downloaded
  case failed(String)
}

@MainActor
class OfflineModelManager: ObservableObject {
  static let shared = OfflineModelManager()
  
  @Published var birdNetState: ModelDownloadState = .notDownloaded
  @Published var natureLMState: ModelDownloadState = .notDownloaded
  
  /// The two files that make up offline BirdNET.
  private struct ModelFile {
    let fileName: String
    let url: String
    let minBytes: Int      // anything smaller is an error page, not a model
    let approxBytes: Int64 // for overall progress across both downloads
  }

  private static let base =
    "https://github.com/birdnet-team/BirdNET-Analyzer/raw/v1.5.1/birdnet_analyzer/checkpoints/V2.4/"

  /// Sound classifier (~51.7 MB).
  private let audioModel = ModelFile(
    fileName: "BirdNET_GLOBAL_6K_V2.4.tflite",
    url: base + "BirdNET_GLOBAL_6K_V2.4_Model_FP32.tflite",
    minBytes: 10_000_000, approxBytes: 51_726_412)

  /// Location + week model that predicts which species occur where (~14.8 MB).
  private let locationModel = ModelFile(
    fileName: "BirdNET_GLOBAL_6K_V2.4_MData_Model_V2_FP16.tflite",
    url: base + "BirdNET_GLOBAL_6K_V2.4_MData_Model_V2_FP16.tflite",
    minBytes: 5_000_000, approxBytes: 14_770_468)

  private var modelsDirectory: URL {
    FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask)[0]
      .appendingPathComponent("Models")
  }

  init() {
    try? FileManager.default.createDirectory(
      at: modelsDirectory,
      withIntermediateDirectories: true
    )
    checkExistingDownloads()
  }

  private func path(_ file: ModelFile) -> URL {
    modelsDirectory.appendingPathComponent(file.fileName)
  }

  private func isValid(_ file: ModelFile, at url: URL) -> Bool {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    return size >= file.minBytes
  }

  private func isPresent(_ file: ModelFile) -> Bool {
    isValid(file, at: path(file))
  }

  /// "Downloaded" means both files are present. An install from before the
  /// location model existed shows as not downloaded, and tapping Download then
  /// fetches only the missing location model.
  func checkExistingDownloads() {
    for file in [audioModel, locationModel] where !isPresent(file) {
      // Remove leftovers such as an HTML/"Not Found" body saved by a failed download
      try? FileManager.default.removeItem(at: path(file))
    }
    birdNetState = (isPresent(audioModel) && isPresent(locationModel)) ? .downloaded : .notDownloaded
  }

  var birdNetModelURL: URL? {
    isPresent(audioModel) ? path(audioModel) : nil
  }

  var locationModelURL: URL? {
    isPresent(locationModel) ? path(locationModel) : nil
  }

  var isBirdNetDownloaded: Bool {
    if case .downloaded = birdNetState { return true }
    return false
  }

  func downloadBirdNet() async {
    let needed = [audioModel, locationModel].filter { !isPresent($0) }
    guard !needed.isEmpty else { birdNetState = .downloaded; return }

    let totalBytes = needed.reduce(Int64(0)) { $0 + $1.approxBytes }
    var doneBytes: Int64 = 0
    birdNetState = .downloading(progress: 0)

    do {
      for file in needed {
        guard let url = URL(string: file.url) else { continue }
        let before = doneBytes
        let progressDelegate = DownloadProgressDelegate { [weak self] fraction in
          let overall = Double(before) + fraction * Double(file.approxBytes)
          Task { @MainActor in
            if case .downloading = self?.birdNetState {
              self?.birdNetState = .downloading(progress: overall / Double(totalBytes))
            }
          }
        }

        let (tempURL, response) = try await URLSession.shared
          .download(from: url, delegate: progressDelegate)

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
          let code = (response as? HTTPURLResponse)?.statusCode ?? -1
          throw AppError.message("Download failed (HTTP \(code))")
        }
        guard isValid(file, at: tempURL) else {
          throw AppError.message("Downloaded file is not a valid BirdNET model")
        }

        try? FileManager.default.removeItem(at: path(file))
        try FileManager.default.moveItem(at: tempURL, to: path(file))
        doneBytes += file.approxBytes
        print("[OfflineModel] Downloaded \(file.fileName)")
      }
      birdNetState = .downloaded

    } catch {
      birdNetState = .failed(error.localizedDescription)
      print("[OfflineModel] Download failed: \(error)")
    }
  }

  func deleteBirdNet() {
    for file in [audioModel, locationModel] {
      try? FileManager.default.removeItem(at: path(file))
    }
    birdNetState = .notDownloaded
  }
}

/// Reports download progress for the async `download(from:delegate:)` call
/// by observing the task's `Progress` once the task is created.
private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate {
  private let onProgress: (Double) -> Void
  private var observation: NSKeyValueObservation?

  init(onProgress: @escaping (Double) -> Void) {
    self.onProgress = onProgress
  }

  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    observation = task.progress.observe(\.fractionCompleted) { [onProgress] progress, _ in
      onProgress(progress.fractionCompleted)
    }
  }
}

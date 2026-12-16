import Foundation
import AVFoundation

/// After a service, joins OBS's recording files back into one full-service file, while the
/// sermon keeps its own file. Start sermon and End sermon split the recording, so a Sunday
/// leaves three files in OBS's recordings folder: before the sermon, the sermon, and after.
/// The Mac reads them through `recordingsFolder` (a shared folder from the OBS computer)
/// and writes "<date> Full service.mp4" beside them, copying the video and sound as they are
/// (no re-encoding, so it takes about as long as copying the files). The three files are kept.
enum ServiceJoin {
    static let mediaTypes: Set<String> = ["mp4", "mov", "m4v"]

    /// The file name from a path OBS gave, Windows ("C:\Videos\a.mp4") or Mac ("/Users/x/a.mp4").
    static func fileName(_ obsPath: String) -> String {
        String(obsPath.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last ?? "")
    }

    /// The same file as this Mac sees it, in the recordings folder.
    static func localURL(_ obsPath: String, folder: String) -> URL? {
        let name = fileName(obsPath)
        guard !name.isEmpty, !folder.isEmpty, name != ".", name != ".." else { return nil }
        return URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name)
    }

    /// The service's files in order. OBS names files by date and time, so by name the file
    /// just before the sermon is the start of the service, if it's from the same day. The
    /// file after is the one OBS saved when the recording stopped, or nil when the recording
    /// stopped during the sermon.
    static func parts(sermon: String, after: String?, in names: [String]) -> [String] {
        let media = names.filter { mediaTypes.contains(($0 as NSString).pathExtension.lowercased()) }.sorted()
        let day = String(sermon.prefix(10))
        var out: [String] = []
        if let i = media.firstIndex(of: sermon), i > 0, media[i - 1].hasPrefix(day) { out.append(media[i - 1]) }
        out.append(sermon)
        if let after, after != sermon, media.contains(after) { out.append(after) }
        return out
    }

    /// "2026-12-20 Full service.mp4", or with a number if that name is taken.
    static func outputName(sermon: String, taken: Set<String>) -> String {
        let ext = (sermon as NSString).pathExtension.lowercased() == "mov" ? "mov" : "mp4"
        let day = sermon.count >= 10 ? String(sermon.prefix(10)) : "Service"
        var name = "\(day) Full service.\(ext)"
        var n = 2
        while taken.contains(name) { name = "\(day) Full service \(n).\(ext)"; n += 1 }
        return name
    }

    /// Waits until each file is there and has stopped growing (OBS and the network share
    /// may still be writing), up to about two minutes.
    static func waitUntilWritten(_ urls: [URL], tries: Int = 40) async -> Bool {
        var last: [URL: Int] = [:]
        for _ in 0..<tries {
            var steady = true
            for u in urls {
                let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? -1
                if size <= 0 || last[u] != size { steady = false }
                last[u] = size
            }
            if steady { return true }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        return false
    }

    /// Joins the files end to end into `output`. Returns nil when done, or what went wrong.
    static func join(_ files: [URL], to output: URL) async -> String? {
        guard !files.isEmpty else { return "No files to join." }
        let composition = AVMutableComposition()
        do {
            for f in files {
                let asset = AVURLAsset(url: f)
                let duration = try await asset.load(.duration)
                guard duration.isNumeric, duration.seconds > 0 else { return "\(f.lastPathComponent) has no video in it." }
                try await composition.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: asset, at: composition.duration)
            }
        } catch {
            return "Couldn't read the recording files (\(error.localizedDescription)). They need to be MP4, Hybrid MP4 or MOV: set this in OBS, Settings > Output > Recording Format."
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            return "This Mac can't join these files."
        }
        export.outputURL = output
        export.outputFileType = output.pathExtension.lowercased() == "mov" ? .mov : .mp4
        export.shouldOptimizeForNetworkUse = false
        await export.export()
        switch export.status {
        case .completed: return nil
        case .cancelled: return "Joining was stopped."
        default:
            try? FileManager.default.removeItem(at: output)
            return "Joining failed: \(export.error?.localizedDescription ?? "unknown reason")."
        }
    }
}

import DotCore
import Foundation

/// What a finished take's audio looked like, kept so a cut-off take can be
/// explained afterwards.
///
/// Every take logs `audio.profile`: the loudest sample of each second, with `z`
/// for a second of exact digital zeros. Zeros mean the microphone stopped
/// sending sound (a Bluetooth drop); a quiet number means it was sending, and
/// heard nothing. With `defaults write com.anandlo.dot dot.saveTakes -bool true`
/// the last few takes are also kept as WAV files in `~/Library/Logs/Dot/takes`,
/// so one can be played back. It is off by default: it keeps your voice on disk.
enum TakeDiagnostics {
    static let keptTakes = 5

    static func record(_ samples: [Int16]) {
        // Tests run whole stops: they must not leave files behind.
        guard NSClassFromString("XCTestCase") == nil, !samples.isEmpty else { return }
        Task.detached(priority: .utility) {
            log(samples)
            if UserDefaults.standard.bool(forKey: "dot.saveTakes") { save(samples) }
        }
    }

    private static func log(_ samples: [Int16]) {
        let rate = Int(Resampler.targetSampleRate)
        var levels: [String] = []
        var zeroSeconds = 0
        var start = 0
        while start < samples.count {
            let end = min(start + rate, samples.count)
            var peak = 0
            for sample in samples[start..<end] { peak = max(peak, abs(Int(sample))) }
            if peak == 0 {
                levels.append("z")
                zeroSeconds += 1
            } else {
                levels.append(String(Int((20 * log10(Double(peak) / 32768)).rounded())))
            }
            start = end
        }
        var longestZeros = 0
        var run = 0
        for sample in samples {
            run = sample == 0 ? run + 1 : 0
            longestZeros = max(longestZeros, run)
        }
        Log.shared.info("audio.profile", [
            "seconds": .int(levels.count),
            "zero_seconds": .int(zeroSeconds),
            "longest_zero_ms": .int(longestZeros * 1000 / rate),
            "peak_dbfs_per_second": .string(levels.joined(separator: " ")),
        ])
    }

    private static func save(_ samples: [Int16]) {
        let manager = FileManager.default
        let folder = Log.directoryURL().appendingPathComponent("takes", isDirectory: true)
        try? manager.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let url = folder.appendingPathComponent("take-\(stamp).wav")
        guard manager.createFile(
            atPath: url.path,
            contents: WAVWriter.encode(samples: samples),
            attributes: [.posixPermissions: 0o600]
        ) else { return }
        // The names sort by time, so the oldest are first.
        let takes = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("take-") && $0.hasSuffix(".wav") }
            .sorted()
        for name in takes.dropLast(keptTakes) {
            try? manager.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

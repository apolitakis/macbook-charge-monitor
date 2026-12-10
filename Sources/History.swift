import Foundation

/// Remembers a few readings over time for the pop-out graphs: every sample for the last hour
/// (in memory), plus one-minute averages for the last 7 days (on disk, as a CSV file in
/// ~/Library/Application Support/ChargeMonitor). The power log keeps [charger input, Mac usage];
/// the thermals log keeps [CPU °C, GPU °C, fan RPMs…]. A reading that's missing is NaN.
final class History {
    struct Sample {
        var time: TimeInterval      // seconds since 1970
        var duration: TimeInterval  // how much time this sample covers
        var values: [Double]
    }

    static let retention: TimeInterval = 7 * 86_400

    let seriesCount: Int
    private var seconds: [Sample] = []
    private var minutes: [Sample] = []
    private var pending: (minute: Int, sums: [Double], count: Int)?
    private let file: URL

    init(fileName: String, seriesCount: Int,
         directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChargeMonitor")) {
        self.seriesCount = seriesCount
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appendingPathComponent(fileName)

        let cutoff = Date().timeIntervalSince1970 - Self.retention
        let lines = (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n") ?? []
        minutes = lines.compactMap { line in
            // A row with a different number of columns (say, from a Mac with more fans) is dropped.
            let fields = line.split(separator: ",").compactMap { Double($0) }
            guard fields.count == 1 + seriesCount, fields[0] >= cutoff else { return nil }
            return Sample(time: fields[0], duration: 60, values: Array(fields.dropFirst()))
        }
        if minutes.count < lines.count { rewriteFile() }
    }

    var latest: Sample? { seconds.last }

    func record(_ values: [Double], at time: TimeInterval = Date().timeIntervalSince1970) {
        precondition(values.count == seriesCount)
        // Opening the menu triggers an extra reading; keep it to one sample a second.
        if let last = seconds.last, time - last.time < 0.5 { return }
        seconds.append(Sample(time: time, duration: 1, values: values))
        if let firstKept = seconds.firstIndex(where: { $0.time >= time - 3600 }), firstKept > 0 {
            seconds.removeFirst(firstKept)
        }

        let minute = Int(time / 60)
        if let p = pending, p.minute != minute {
            saveMinute(p)
            pending = nil
        }
        var p = pending ?? (minute, [Double](repeating: 0, count: seriesCount), 0)
        for i in values.indices { p.sums[i] += values[i] }
        p.count += 1
        pending = p
    }

    /// Everything since `start`, at the finest resolution available for each stretch of time.
    func samples(since start: TimeInterval) -> [Sample] {
        let liveStart = seconds.first?.time ?? .infinity
        let older = minutes.filter { $0.time + $0.duration > start && $0.time + $0.duration <= liveStart }
        return older + seconds.filter { $0.time >= start }
    }

    private func saveMinute(_ p: (minute: Int, sums: [Double], count: Int)) {
        let sample = Sample(time: TimeInterval(p.minute * 60), duration: 60,
                            values: p.sums.map { $0 / Double(p.count) })
        minutes.append(sample)

        let cutoff = sample.time - Self.retention
        if let first = minutes.first, first.time < cutoff - 86_400 {
            // Trim expired rows about once a day rather than rewriting the file every minute.
            minutes.removeAll { $0.time < cutoff }
            rewriteFile()
        } else if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line(sample).utf8))
            try? handle.close()
        } else {
            rewriteFile()  // the first save creates the file
        }
    }

    private func line(_ s: Sample) -> String {
        ([String(format: "%.0f", s.time)] + s.values.map { String(format: "%.2f", $0) }).joined(separator: ",") + "\n"
    }

    private func rewriteFile() {
        try? minutes.map(line).joined().write(to: file, atomically: true, encoding: .utf8)
    }
}

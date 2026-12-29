import Foundation

/// The last successful live read. Both timestamps are Unix seconds, rates are points per hour.
struct WeeklyStatus: Codable, Equatable {
    let timestamp: TimeInterval
    var weeklyPercentLeft: Int?
    var weeklyPercentUsed: Int?
    var resetsAtEpoch: TimeInterval?
    var banked: Int?
    var credits: Double?
    var burnRatePerHour1h: Double?
    var burnRatePerHour24h: Double?
    var projectedPercentLeftAtReset: Double?

    var pace: Double? { burnRatePerHour1h ?? burnRatePerHour24h }

    // Synthesized Encodable would omit missing fields. Scripts need a stable set of keys.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(weeklyPercentLeft, forKey: .weeklyPercentLeft)
        try c.encode(weeklyPercentUsed, forKey: .weeklyPercentUsed)
        try c.encode(resetsAtEpoch, forKey: .resetsAtEpoch)
        try c.encode(banked, forKey: .banked)
        try c.encode(credits, forKey: .credits)
        try c.encode(burnRatePerHour1h, forKey: .burnRatePerHour1h)
        try c.encode(burnRatePerHour24h, forKey: .burnRatePerHour24h)
        try c.encode(projectedPercentLeftAtReset, forKey: .projectedPercentLeftAtReset)
    }

    func write(in dir: URL) throws {
        let data = try JSONEncoder().encode(self)
        let destination = dir.appendingPathComponent("status.json")
        var template = Array(dir.appendingPathComponent(".status.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template) // exclusive creation, owner-only from the first byte
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temp = String(cString: template)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            // Readers holding the old inode keep a complete snapshot through the swap.
            guard rename(temp, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            unlink(temp)
            throw error
        }
    }
}

/// Owned by the single in-flight poll. Reuse successful log entries on launch, then stay in memory.
final class WeeklyHistory {
    private struct Sample {
        let time: TimeInterval
        let left: Int
        let reset: TimeInterval
    }

    private static let sampleTolerance: TimeInterval = 10 * 60 // two normal poll intervals
    private static let resetTolerance: TimeInterval = 60
    private var seriesReset: TimeInterval?
    private var samples: [Sample] = []
    private let dir: URL
    private var seeded = false

    init(dir: URL) { self.dir = dir }

    /// No live reading means no change to either the history or the file.
    func record(_ snapshot: Snapshot?, onWriteError: () -> Void) -> WeeklyStatus? {
        guard let snap = snapshot, snap.source == .live else { return nil }
        let time = snap.asOf.timeIntervalSince1970
        guard time.isFinite else { return nil }
        if !seeded {
            seed(from: dir.appendingPathComponent("gauge.log"))
            seeded = true
        }
        let status = measure(snap, at: time)
        do { try status.write(in: dir) } catch { onWriteError() }
        return status
    }

    private func measure(_ snap: Snapshot, at time: TimeInterval) -> WeeklyStatus {
        let weekly = snap.windows.first(where: \.isSevenDayQuota)
        let balance = snap.creditsBalance.flatMap { $0.isFinite && !snap.creditsUnlimited ? $0 : nil }
        var status = WeeklyStatus(timestamp: time, weeklyPercentLeft: weekly?.remainingPercent,
                                  weeklyPercentUsed: weekly?.usedPercent, banked: snap.resetsAvailable, credits: balance)
        guard let weekly, let reset = weekly.resetsAt?.timeIntervalSince1970, reset.isFinite else { return status }
        status.resetsAtEpoch = reset
        guard reset > time else { return status }

        let current = Sample(time: time, left: weekly.remainingPercent, reset: reset)
        append(current)
        let cutoff = time - 24 * 3600 - Self.sampleTolerance
        samples.removeAll { $0.time < cutoff }
        status.burnRatePerHour1h = rate(ending: current, hours: 1)
        status.burnRatePerHour24h = rate(ending: current, hours: 24)
        if let pace = status.pace {
            let projected = Double(current.left) - pace * ((reset - time) / 3600)
            if projected.isFinite { status.projectedPercentLeftAtReset = max(0, projected) }
        }
        return status
    }

    private func append(_ sample: Sample) {
        // Codex can shift the reported reset by a few seconds. Compare to a fixed anchor
        // even after pruning, but never carry readings past the last reported reset.
        if let last = samples.last, let anchor = seriesReset,
           abs(sample.reset - anchor) > Self.resetTolerance || sample.time >= last.reset
            || sample.left > last.left || sample.time < last.time {
            samples.removeAll(keepingCapacity: true)
        }
        if samples.isEmpty { seriesReset = sample.reset }
        if samples.last?.time == sample.time { samples.removeLast() }
        samples.append(sample)
    }

    private func rate(ending current: Sample, hours: TimeInterval) -> Double? {
        let target = current.time - hours * 3600
        guard let start = samples.min(by: { abs($0.time - target) < abs($1.time - target) }),
              start.time < current.time, abs(start.time - target) <= Self.sampleTolerance else { return nil }
        return Double(start.left - current.left) * 3600 / (current.time - start.time)
    }

    private func seed(from url: URL) {
        // Only the bounded tail is needed, even after years of polling. Ignore a partial first line.
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        let limit: UInt64 = 1 << 20
        guard let end = try? file.seekToEnd() else { return }
        // Include one byte of context. At a line boundary this is a newline, so the
        // first item we discard is empty rather than the first complete observation.
        let clipped = end > limit
        let offset = clipped ? end - limit - 1 : 0
        guard (try? file.seek(toOffset: offset)) != nil,
              let data = try? file.read(upToCount: Int(end - offset)) else { return }
        let iso = ISO8601DateFormatter()
        let pattern = #/^(\S+) read ok in [0-9.,]+s · Weekly (\d{1,3})% left resets (\d+)(?:, | · |$)/#
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        for line in lines.dropFirst(clipped ? 1 : 0) {
            guard let match = line.prefixMatch(of: pattern),
                  let time = iso.date(from: String(match.1))?.timeIntervalSince1970,
                  let left = Int(match.2), (0...100).contains(left),
                  let reset = Double(match.3), reset.isFinite, reset > time else { continue }
            append(Sample(time: time, left: left, reset: reset))
        }
    }
}

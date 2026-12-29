import Foundation

func testWeeklyStatus(in dir: URL) throws {
    let fm = FileManager.default
    let url = dir.appendingPathComponent("status.json")
    let credits = dir.appendingPathComponent("credits.json")
    let creditBytes = try Data(contentsOf: credits)
    let t: TimeInterval = 1_800_000_000
    let reset = t + 10 * 3600
    func live(_ offset: Double, _ left: Int, until: Double? = nil) -> Snapshot {
        var s = Snapshot(asOf: Date(timeIntervalSince1970: t + offset), source: .live)
        s.windows = [UsageWindow(usedPercent: 100 - left, minutes: 10080,
                                 resetsAt: Date(timeIntervalSince1970: until ?? reset)),
                     UsageWindow(usedPercent: 99, minutes: 300, resetsAt: Date(timeIntervalSince1970: t + 60))]
        s.creditsBalance = 1200.25
        s.resetsAvailable = 0
        return s
    }
    func record(_ history: WeeklyHistory, _ snap: Snapshot?) -> WeeklyStatus? {
        history.record(snap) { check(false, "unexpected status write error") }
    }
    func series(_ readings: Snapshot...) -> WeeklyStatus {
        let history = WeeklyHistory(dir: dir)
        return readings.map { record(history, $0)! }.last!
    }
    func read() throws -> WeeklyStatus { try JSONDecoder().decode(WeeklyStatus.self, from: Data(contentsOf: url)) }
    let history = WeeklyHistory(dir: dir)
    check(record(history, nil) == nil && !fm.fileExists(atPath: url.path), "failed first read creates no status")
    let first = record(history, live(-86400, 99))!
    check(first.pace == nil && first.projectedPercentLeftAtReset == nil, "one reading cannot establish pace")
    let old = try FileHandle(forReadingFrom: url)
    defer { try? old.close() }
    _ = record(history, live(-3600, 97))
    let current = record(history, live(0, 95))!
    check(current.timestamp == t && current.resetsAtEpoch == reset, "both times are Unix seconds")
    check(current.weeklyPercentLeft == 95 && current.weeklyPercentUsed == 5, "weekly values ignore tighter short window")
    check(current.banked == 0 && current.credits == 1200.25, "zero banked and fractional credit balance survive")
    check(current.burnRatePerHour1h == 2 && current.burnRatePerHour24h == 4.0 / 24, "one-hour and daily rates differ")
    check(current.projectedPercentLeftAtReset == 75, "projection prefers one-hour pace")
    check(try read() == current, "replacement decodes to current reading")
    let held = try JSONDecoder().decode(WeeklyStatus.self, from: old.readToEnd() ?? Data())
    check(held == first, "reader holding old file sees complete first snapshot after two renames")
    let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
    check(permissions?.intValue == 0o600, "snapshot is owner-only")
    let bytes = try Data(contentsOf: url)
    var fallback = live(60, 94)
    fallback.source = .sessionLogs
    check(record(history, nil) == nil && record(history, fallback) == nil, "failed poll and fallback are not live readings")
    check(try Data(contentsOf: url) == bytes, "failed poll and fallback preserve exact status bytes")
    var invalid = current
    invalid.credits = .infinity
    do { try invalid.write(in: dir); check(false, "non-finite JSON accepted") }
    catch { check(try Data(contentsOf: url) == bytes, "encoding failure leaves old status intact") }

    let flat = series(live(-86400, 99), live(-3600, 95), live(0, 95))
    check(flat.pace == 0 && flat.projectedPercentLeftAtReset == 95, "zero hourly burn beats nonzero daily burn")
    let day = series(live(-86400, 95), live(-600, 82), live(0, 71))
    check(day.burnRatePerHour1h == nil && day.burnRatePerHour24h == 1 && day.projectedPercentLeftAtReset == 61,
          "daily pace fills a missing hourly anchor")
    check(series(live(-3600, 60), live(0, 40)).projectedPercentLeftAtReset == 0, "projection floors at zero")
    check(series(live(-3600, 97), live(0, 95, until: t + 1800)).pace == nil, "earlier reset starts fresh")
    let changed = series(live(-86400, 99), live(-3600, 97), live(0, 95, until: reset + 1))
    check(changed.pace == nil && changed.projectedPercentLeftAtReset == nil, "changed reset invalidates both anchors")
    check(series(live(-3600, 97, until: t), live(0, 95)).pace == nil, "rollover never spans two periods")
    check(series(live(-3600, 97), live(-100, 92), live(0, 95)).pace == nil, "same-reset quota restoration breaks the series")
    check(series(live(-3600, 97), live(0, 95), live(-5, 93)).pace == nil, "backward clock cannot produce a rate")
    check(series(live(0, 96), live(0, 95)).pace == nil, "duplicate timestamps cannot divide by zero")
    check(series(live(-3600, 97), live(-3600, 96), live(0, 95)).pace == 1, "latest duplicate wins")
    check(series(live(-2999, 97), live(0, 95)).pace == nil, "too little coverage is unknown")
    check(series(live(-4201, 97), live(0, 95)).pace == nil, "stale anchor is not an hour")
    check(series(live(-87001, 97), live(0, 95)).pace == nil, "old sample falls outside the daily tolerance")
    check(series(live(-3000, 100), live(0, 95)).pace == 6, "inclusive tolerance uses actual elapsed time")
    check(series(live(-3900, 100), live(-3570, 98), live(-3300, 96), live(0, 95)).pace == 3 * 3600.0 / 3570,
          "nearest anchor wins even with irregular polls")
    let half = series(live(-3600, 96, until: t + 1800), live(0, 95, until: t + 1800))
    check(half.projectedPercentLeftAtReset == 94.5, "fractional hours and projections keep precision")
    for offset in [-1.0, 0.0] {
        let expired = series(live(-3600, 98, until: t + offset), live(0, 95, until: t + offset))
        check(expired.pace == nil && expired.projectedPercentLeftAtReset == nil, "expired or exact reset has no forecast (\(offset))")
    }
    var missing = live(0, 95)
    missing.windows[0].resetsAt = nil
    missing.creditsBalance = .nan
    let unknown = series(live(-3600, 97), missing)
    check(unknown.weeklyPercentLeft == 95 && unknown.resetsAtEpoch == nil && unknown.pace == nil,
          "missing reset keeps observed usage without inferring a period")
    check(try read().credits == nil, "non-finite balance is unavailable")
    missing.windows[0].resetsAt = Date(timeIntervalSince1970: .infinity)
    check(series(missing).resetsAtEpoch == nil, "non-finite reset becomes null")
    missing.windows.removeFirst()
    missing.resetsAvailable = nil
    missing.creditsBalance = 42
    missing.creditsUnlimited = true
    let short = series(missing)
    let fields = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let keys: Set<String> = ["timestamp", "weeklyPercentLeft", "weeklyPercentUsed", "resetsAtEpoch", "banked", "credits",
                             "burnRatePerHour1h", "burnRatePerHour24h", "projectedPercentLeftAtReset"]
    check(Set(fields.keys) == keys, "exact nine-field schema")
    check(fields.filter { $0.key != "timestamp" }.allSatisfy { $0.value is NSNull }, "short-only read and unlimited balance encode explicit nulls")
    check(try read() == short, "all-null optional fields round trip")
    missing.windows[0].minutes = 1440
    check(series(missing).weeklyPercentLeft == nil, "daily window is not weekly")
    check(try Data(contentsOf: credits) == creditBytes, "credit history is byte-for-byte unchanged")
    check(!CreditHistory(dir: dir).isEmpty, "existing credits.json still loads")

    let blocked = dir.appendingPathComponent("blocked")
    try fm.createDirectory(at: blocked.appendingPathComponent("status.json"), withIntermediateDirectories: true)
    var failed = false
    let unsaved = WeeklyHistory(dir: blocked).record(live(0, 95)) { failed = true }
    check(failed && unsaved?.weeklyPercentLeft == 95, "rename failure reports an error without losing UI data")
    check(try fm.contentsOfDirectory(atPath: blocked.path) == ["status.json"], "failed rename cleans up its temporary file")

    let log = dir.appendingPathComponent("gauge.log")
    func line(_ offset: Double, _ left: Int, _ suffix: String = "") -> String {
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: t + offset))
        return "\(stamp) read ok in 0.42s · Weekly \(left)% left resets \(Int(reset))\(suffix) · banked 0 exp  · credits 1,200\n"
    }
    let fixture = line(-86400, 99) + "unrelated diagnostic\n" + line(-3600, 97, ", 5-hour 1% left resets 1800000060")
        + line(-3590, 101) + "2027-01-15T07:00:00Z read failed: Weekly 0% left resets 1800036000\n"
    try Data(fixture.utf8).write(to: log)
    let restarted = series(live(0, 95))
    let fractional = series(live(0, 95, until: reset + 0.75))
    check(fractional.burnRatePerHour1h == 2 && fractional.burnRatePerHour24h == 4.0 / 24,
          "fractional reset matches the integer second stored in the log")
    check(fractional.resetsAtEpoch == reset + 0.75 && abs((fractional.projectedPercentLeftAtReset ?? 0) - (75 - 1.5 / 3600)) < 1e-9,
          "snapshot and projection retain the precise reset time")
    check(restarted == current, "restart restores both rates from legacy log and skips malformed or failed reads")
    check(try Data(contentsOf: log) == Data(fixture.utf8), "history seed does not edit gauge.log")
    try Data((line(-3600, 90) + line(-1800, 99)).utf8).write(to: log)
    check(series(live(0, 89)).pace == nil, "restart respects a mid-window quota restoration")
    try Data((String(repeating: "x", count: 1 << 20) + "\n" + line(-3600, 97)).utf8).write(to: log)
    check(series(live(0, 95)).pace == 2, "bounded tail skips a truncated first record")
    let anchor = line(-3600, 97)
    let tail = anchor + String(repeating: "x", count: (1 << 20) - anchor.utf8.count)
    try Data(("prefix\n" + tail).utf8).write(to: log)
    check(series(live(0, 95)).pace == 2, "complete first record at the exact tail boundary is retained")
    try Data(("partial" + tail).utf8).write(to: log)
    check(series(live(0, 95)).pace == nil, "timestamp inside a clipped line is not a record")
}

import Foundation

// Pure data types and functions. No network, no Keychain, no AppKit.
// Everything in this file is exercised by Tests/main.swift.

struct ClaudeSpend: Equatable, Sendable {
    let usedMinor: Int
    let limitMinor: Int
    let exponent: Int
    let currency: String

    var used: Double { Double(usedMinor) / divisor }
    var limit: Double { Double(limitMinor) / divisor }
    var remaining: Double { Double(max(limitMinor - usedMinor, 0)) / divisor }
    // Floor, not round, so 84.5% reads as 84% like the Claude desktop app.
    var percent: Int { limitMinor > 0 ? Int(Double(usedMinor) * 100 / Double(limitMinor)) : 0 }

    private var divisor: Double { pow(10.0, Double(exponent)) }
}

struct ClaudeWindow: Equatable, Sendable {
    let label: String
    let utilization: Double
    let resetsAt: Date?
}

struct ClaudeUsage: Equatable, Sendable {
    let plan: String?
    let spend: ClaudeSpend?          // Enterprise/Team monthly spend limit
    let windows: [ClaudeWindow]      // 5-hour and 7-day windows on plans that have them

    // Spend limit wins when present; otherwise the fuller rate window.
    var percent: Int? {
        if let spend { return spend.percent }
        return windows.map(\.utilization).max().map { Int($0) }
    }

    var shortStatus: String { percent.map { "\($0)%" } ?? "n/a" }

    // Any limit used up, including the 5-hour window that pace ignores.
    var limitReached: Bool {
        if let spend, spend.limitMinor > 0, spend.usedMinor >= spend.limitMinor { return true }
        return windows.contains { $0.utilization >= 100 }
    }
}

struct CodexWindow: Equatable, Sendable {
    let usedPercent: Double
    let windowSeconds: Int?
    let resetAt: Date?

    var label: String {
        guard let seconds = windowSeconds else { return "Rate limit" }
        if seconds == 604_800 { return "Weekly limit" }
        return "\(seconds / 3600)-hour limit"
    }
}

struct CodexSpend: Equatable, Sendable {
    let used: Double?
    let limit: Double?
    let remaining: Double?
    let unit: String?
    let usedPercent: Double
    let resetAt: Date?
}

struct CodexUsage: Equatable, Sendable {
    let planType: String?
    let spend: CodexSpend?
    let primary: CodexWindow?
    let secondary: CodexWindow?
    let unlimitedCredits: Bool
    let limitReached: Bool

    // Show the fullest spending or rate limit. Nil when no metered limit is reported.
    var percent: Int? {
        let values = [spend?.usedPercent, primary?.usedPercent, secondary?.usedPercent].compactMap { $0 }
        return values.max().map { Int($0) }
    }

    // Reported as reached, or any limit at 100%, including the 5-hour window.
    var anyLimitReached: Bool {
        limitReached || [spend?.usedPercent, primary?.usedPercent, secondary?.usedPercent]
            .contains { ($0 ?? 0) >= 100 }
    }

    var shortStatus: String {
        if limitReached { return "LIMITED" }
        if let percent { return "\(percent)%" }
        return unlimitedCredits ? "OK" : "n/a"
    }
}

enum UsageError: LocalizedError, Equatable {
    case missingField(String)
    case invalidField(String)
    case credentialsUnavailable(String)
    case unauthorized(String)
    case http(Int)
    case rateLimited(retryAfter: TimeInterval?)

    var errorDescription: String? {
        switch self {
        case .invalidField(let field): return "response has invalid \(field)"
        case .missingField(let field): return "response missing \(field)"
        case .credentialsUnavailable(let why): return why
        case .unauthorized(let who): return "\(who) token rejected; open \(who) to refresh it"
        case .http(let code): return "HTTP \(code)"
        case .rateLimited: return "rate limited (HTTP 429)"
        }
    }
}

// MARK: - Rate limiting

// Retry-After is either delta-seconds or an HTTP date (RFC 9110 section 10.2.3).
func parseRetryAfter(_ header: String?, now: Date) -> TimeInterval? {
    guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
    if let seconds = Double(raw) { return seconds.isFinite && seconds >= 0 ? seconds : nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: raw) else { return nil }
    return max(0, date.timeIntervalSince(now))
}

// Without Retry-After, wait 5 minutes, then 10 for every later 429 in a row.
// Longer waits left the bar showing nothing for half an hour at a time while
// the endpoint was usually answering again within minutes. A server-supplied
// delay wins but is capped at an hour so a bogus header cannot stall the app.
func rateLimitDelay(strikes: Int, retryAfter: TimeInterval?) -> TimeInterval {
    if let retryAfter { return min(retryAfter, 3_600) }
    return strikes <= 1 ? 300 : 600
}

extension UsageError {
    // Failures that mean the reading itself is wrong or unreachable for good:
    // signed out, token rejected, or a response this app cannot read.
    var discardsReading: Bool {
        switch self {
        case .credentialsUnavailable, .unauthorized, .missingField, .invalidField: return true
        case .http, .rateLimited: return false
        }
    }
}

// Whether a failure should clear the last good reading. Network errors (common
// right after the Mac wakes), server errors and 429s keep it on screen as stale.
func discardsReading(_ error: Error) -> Bool {
    if let usage = error as? UsageError { return usage.discardsReading }
    return error is DecodingError
}

// One line for build/stderr.log. Never includes tokens or response bodies.
func failureLogLine(service: String, error: Error, at date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .current
    var line = "\(formatter.string(from: date)) \(service): \(error.localizedDescription)"
    if case UsageError.rateLimited(let retryAfter) = error {
        line += retryAfter.map { ", Retry-After \(Int($0))s" } ?? ", no Retry-After"
    }
    return line
}

// One service's display state. A transient failure (see discardsReading) keeps
// the last good reading on screen; a 429 also schedules the next attempt.
struct Feed<Usage> {
    private(set) var usage: Usage?
    private(set) var usageAt: Date?
    private(set) var error: Error?
    private(set) var strikes = 0
    private(set) var retryAt: Date?

    var isStale: Bool { usage != nil && error != nil }

    func isDue(_ now: Date) -> Bool { retryAt.map { now >= $0 } ?? true }

    mutating func record(_ result: Result<Usage, Error>, now: Date) {
        switch result {
        case .success(let value):
            usage = value; usageAt = now; error = nil; strikes = 0; retryAt = nil
        case .failure(let failure):
            error = failure
            if case UsageError.rateLimited(let retryAfter) = failure {
                strikes += 1
                retryAt = now.addingTimeInterval(rateLimitDelay(strikes: strikes, retryAfter: retryAfter))
            } else {
                strikes = 0; retryAt = nil
                if discardsReading(failure) { usage = nil; usageAt = nil }
            }
        }
    }
}

// MARK: - Parsing

// Preserve legitimate overage percentages, but reject values that cannot be
// safely displayed as an integer. Provider values never reach conversion unchecked.
private func validatePercent(_ value: Double, field: String) throws {
    guard value.isFinite, value >= 0, value < Double(Int.max) else {
        throw UsageError.invalidField(field)
    }
}

private func validatedDate(_ seconds: Double) throws -> Date {
    guard seconds.isFinite, (0...253_402_300_799).contains(seconds) else {
        throw UsageError.invalidField("reset timestamp")
    }
    return Date(timeIntervalSince1970: seconds)
}

private func resetDate(at: Double?, after: Double?, now: Date) throws -> Date? {
    if let at { return try validatedDate(at) }
    if let after {
        guard after.isFinite, after >= 0 else { throw UsageError.invalidField("reset interval") }
        return try validatedDate(now.timeIntervalSince1970 + after)
    }
    return nil
}

private struct ClaudeResponse: Decodable {
    struct Money: Decodable { let amountMinor: Int; let currency: String; let exponent: Int }
    struct Spend: Decodable { let used: Money?; let limit: Money? }
    struct Window: Decodable { let utilization: Double?; let resetsAt: FlexibleDate? }
    let spend: Spend?
    let fiveHour: Window?
    let sevenDay: Window?
}

// resets_at has been seen as an ISO 8601 string; accept a unix timestamp too.
struct FlexibleDate: Decodable {
    let date: Date?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let seconds = try? container.decode(Double.self) { date = try validatedDate(seconds); return }
        if let text = try? container.decode(String.self) {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = iso.date(from: text) ?? ISO8601DateFormatter().date(from: text)
            return
        }
        date = nil
    }
}

func parseClaudeUsage(_ data: Data, plan: String? = nil) throws -> ClaudeUsage {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let response = try decoder.decode(ClaudeResponse.self, from: data)

    var spend: ClaudeSpend?
    if let used = response.spend?.used, let limit = response.spend?.limit {
        guard used.amountMinor >= 0, limit.amountMinor >= 0,
              (0...9).contains(used.exponent), used.exponent == limit.exponent,
              used.currency == limit.currency else {
            throw UsageError.invalidField("spend amounts or units")
        }
        if limit.amountMinor > 0 {
            try validatePercent(Double(used.amountMinor) * 100 / Double(limit.amountMinor), field: "spend percent")
        }
        spend = ClaudeSpend(usedMinor: used.amountMinor, limitMinor: limit.amountMinor,
                            exponent: used.exponent, currency: used.currency)
    }

    func window(_ raw: ClaudeResponse.Window?, _ label: String) throws -> ClaudeWindow? {
        guard let raw, let utilization = raw.utilization else { return nil }
        try validatePercent(utilization, field: "utilization")
        return ClaudeWindow(label: label, utilization: utilization, resetsAt: raw.resetsAt?.date)
    }
    let windows = try [window(response.fiveHour, "5-hour limit"), window(response.sevenDay, "Weekly limit")].compactMap { $0 }

    guard spend != nil || !windows.isEmpty else { throw UsageError.missingField("spend limit or rate limits") }
    return ClaudeUsage(plan: plan, spend: spend, windows: windows)
}

private struct CodexResponse: Decodable {
    struct Window: Decodable {
        let usedPercent: Double?
        let limitWindowSeconds: Int?
        let resetAt: Double?
        let resetAfterSeconds: Double?
    }
    struct RateLimit: Decodable { let primaryWindow: Window?; let secondaryWindow: Window? }
    struct Credits: Decodable { let unlimited: Bool? }
    struct SpendControl: Decodable {
        struct IndividualLimit: Decodable {
            let unit: String?
            let limit: FlexibleNumber?
            let used: FlexibleNumber?
            let remaining: FlexibleNumber?
            let usedPercent: Double?
            let resetAt: Double?
            let resetAfterSeconds: Double?
        }
        let reached: Bool?
        let individualLimit: IndividualLimit?
    }
    let planType: String?
    let rateLimit: RateLimit?
    let rateLimitReachedType: String?
    let credits: Credits?
    let spendControl: SpendControl?
}

// Credit amounts are strings in the usage endpoint; accept JSON numbers too.
private struct FlexibleNumber: Decodable {
    let value: Double?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let number: Double?
        if let text = try? container.decode(String.self) { number = Double(text) }
        else { number = try? container.decode(Double.self) }
        if let number, !number.isFinite || number < 0 {
            throw UsageError.invalidField("credit amount")
        }
        value = number
    }
}

func parseCodexUsage(_ data: Data, now: Date = Date()) throws -> CodexUsage {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let response = try decoder.decode(CodexResponse.self, from: data)

    func window(_ raw: CodexResponse.Window?) throws -> CodexWindow? {
        guard let raw, let used = raw.usedPercent else { return nil }
        try validatePercent(used, field: "used percent")
        if let seconds = raw.limitWindowSeconds, seconds <= 0 {
            throw UsageError.invalidField("limit window seconds")
        }
        let reset = try resetDate(at: raw.resetAt, after: raw.resetAfterSeconds, now: now)
        return CodexWindow(usedPercent: used, windowSeconds: raw.limitWindowSeconds, resetAt: reset)
    }

    var spend: CodexSpend?
    if let raw = response.spendControl?.individualLimit {
        let used = raw.used?.value
        let limit = raw.limit?.value
        let percent = raw.usedPercent ?? used.flatMap { used in
            limit.flatMap { $0 > 0 ? used * 100 / $0 : nil }
        }
        if let percent {
            try validatePercent(percent, field: "spend percent")
            let reset = try resetDate(at: raw.resetAt, after: raw.resetAfterSeconds, now: now)
            spend = CodexSpend(used: used, limit: limit, remaining: raw.remaining?.value,
                               unit: raw.unit, usedPercent: percent, resetAt: reset)
        }
    }

    return CodexUsage(planType: response.planType,
                      spend: spend,
                      primary: try window(response.rateLimit?.primaryWindow),
                      secondary: try window(response.rateLimit?.secondaryWindow),
                      unlimitedCredits: response.credits?.unlimited ?? false,
                      limitReached: response.rateLimitReachedType != nil || response.spendControl?.reached == true)
}

// MARK: - Dates

let utc = TimeZone(identifier: "UTC")!

// Claude's monthly spend limit resets at 00:00 UTC on the 1st (shown as 8 PM EDT on the last day).
func nextMonthStartUTC(after date: Date) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    let thisMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: date))!
    return calendar.date(byAdding: .month, value: 1, to: thisMonth)!
}

func daysUntil(_ date: Date, from now: Date) -> Int {
    Int(ceil(date.timeIntervalSince(now) / 86_400))
}

// MARK: - Pace

// How usage compares with the weekdays left before a limit resets. The ratio
// is the share of the limit left over the share of weekday time left: 1.0 means
// exactly on pace, below 1.0 means usage is running ahead of the calendar.
enum Pace: Int, Comparable, Sendable {
    case green, yellow, orange, red, limited

    static func < (lhs: Pace, rhs: Pace) -> Bool { lhs.rawValue < rhs.rawValue }

    var label: String {
        switch self {
        case .green: return "on pace"
        case .yellow: return "running a bit fast"
        case .orange: return "running fast"
        case .red: return "running out"
        case .limited: return "limit reached"
        }
    }
}

func paceFor(usedPercent: Double, weekdaysLeft: Double) -> Pace {
    if usedPercent >= 100 { return .red }
    guard weekdaysLeft > 0 else { return .green }
    let ratio = (100 - usedPercent) / 100 / weekdaysLeft
    if ratio >= 0.9 { return .green }
    if ratio >= 0.7 { return .yellow }
    if ratio >= 0.4 { return .orange }
    return .red
}

struct PaceReading: Equatable, Sendable {
    let label: String
    let usedPercent: Double
    let weekdaysLeft: Double     // 0...1, share of the cycle's weekday time still ahead
    var pace: Pace { paceFor(usedPercent: usedPercent, weekdaysLeft: weekdaysLeft) }

    var line: String { "\(label) \(Int(usedPercent))% used · \(Int((weekdaysLeft * 100).rounded()))% of weekdays left" }
}

// Share of the Monday-to-Friday time in [start, end) that falls after `now`,
// counting partial days, in the given time zone. Nil when the cycle has no weekdays.
func weekdaysLeft(start: Date, end: Date, now: Date, timeZone: TimeZone = .current) -> Double? {
    guard end > start else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let from = min(max(now, start), end)
    var total = 0.0, remaining = 0.0
    var day = calendar.startOfDay(for: start)
    var guardDays = 0
    while day < end, guardDays < 400 {
        guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
        if !calendar.isDateInWeekend(day) {
            total += max(0, min(next, end).timeIntervalSince(max(day, start)))
            remaining += max(0, min(next, end).timeIntervalSince(max(day, from)))
        }
        day = next
        guardDays += 1
    }
    return total > 0 ? remaining / total : nil
}

private func monthBefore(_ date: Date) -> Date? {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    return calendar.date(byAdding: .month, value: -1, to: date)
}

private func reading(_ label: String, used: Double, start: Date?, end: Date?, now: Date,
                     timeZone: TimeZone) -> PaceReading? {
    // A reset already in the past means the reading is from the previous cycle
    // (kept on screen during a 429 back-off); it says nothing about this one.
    guard let start, let end, end > now,
          let left = weekdaysLeft(start: start, end: end, now: now, timeZone: timeZone)
    else { return nil }
    return PaceReading(label: label, usedPercent: used, weekdaysLeft: left)
}

// Limits a day or longer. The 5-hour windows are too short for weekdays to mean anything.
func claudePace(_ usage: ClaudeUsage, now: Date, timeZone: TimeZone = .current) -> [PaceReading] {
    var readings: [PaceReading] = []
    if let spend = usage.spend, spend.limitMinor > 0 {
        let end = nextMonthStartUTC(after: now)
        let used = Double(spend.usedMinor) * 100 / Double(spend.limitMinor)
        if let r = reading("Spend", used: used, start: monthBefore(end), end: end, now: now, timeZone: timeZone) {
            readings.append(r)
        }
    }
    for window in usage.windows where window.label == "Weekly limit" {
        let start = window.resetsAt?.addingTimeInterval(-604_800)
        if let r = reading("Weekly limit", used: window.utilization, start: start, end: window.resetsAt,
                           now: now, timeZone: timeZone) {
            readings.append(r)
        }
    }
    return readings
}

// Codex does not report the spending cycle's length; it resets on the 1st, so
// the cycle is taken to be the calendar month before the reset.
func codexPace(_ usage: CodexUsage, now: Date, timeZone: TimeZone = .current) -> [PaceReading] {
    var readings: [PaceReading] = []
    if let spend = usage.spend, let reset = spend.resetAt,
       let r = reading("Spend", used: spend.usedPercent, start: monthBefore(reset), end: reset,
                       now: now, timeZone: timeZone) {
        readings.append(r)
    }
    for window in [usage.primary, usage.secondary].compactMap({ $0 }) {
        guard let seconds = window.windowSeconds, seconds >= 86_400, let reset = window.resetAt else { continue }
        if let r = reading(window.label, used: window.usedPercent, start: reset.addingTimeInterval(-Double(seconds)),
                           end: reset, now: now, timeZone: timeZone) {
            readings.append(r)
        }
    }
    return readings
}

func worstPace(_ readings: [PaceReading]) -> Pace? { readings.map(\.pace).max() }

// The service's overall color: a used-up limit of any length wins over pace.
func servicePace(_ readings: [PaceReading], limitReached: Bool) -> Pace? {
    limitReached ? .limited : worstPace(readings)
}

// MARK: - Formatting

func formatMoney(_ amount: Double, currency: String) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .currency
    formatter.currencyCode = currency
    formatter.locale = Locale(identifier: "en_US")
    return formatter.string(from: NSNumber(value: amount)) ?? String(format: "%.2f %@", amount, currency)
}

func formatReset(_ date: Date, now: Date, timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.timeZone = timeZone
    formatter.dateFormat = date.timeIntervalSince(now) < 86_400 ? "h:mm a" : "EEE h:mm a"
    return formatter.string(from: date)
}

func menubarText(claude: String, codex: String, claudePace: Pace? = nil, codexPace: Pace? = nil) -> String {
    func part(_ name: String, _ status: String, _ pace: Pace?) -> String {
        "\(name) \(status)" + (pace.map { " (\($0.label))" } ?? "")
    }
    return part("Claude", claude, claudePace) + "  " + part("Codex", codex, codexPace)
}

func claudeLines(_ usage: ClaudeUsage, now: Date, timeZone: TimeZone = .current) -> [String] {
    var lines: [String] = []
    if let spend = usage.spend {
        let reset = nextMonthStartUTC(after: now)
        let resetFormatter = DateFormatter()
        resetFormatter.locale = Locale(identifier: "en_US")
        resetFormatter.timeZone = timeZone
        resetFormatter.dateFormat = "MMM d, h:mm a"
        lines.append("\(formatMoney(spend.used, currency: spend.currency)) of \(formatMoney(spend.limit, currency: spend.currency)) · \(formatMoney(spend.remaining, currency: spend.currency)) left")
        lines.append("Resets in \(daysUntil(reset, from: now)) days (\(resetFormatter.string(from: reset)))")
    }
    for window in usage.windows {
        var line = "\(window.label) \(Int(window.utilization))%"
        if let reset = window.resetsAt { line += " · resets \(formatReset(reset, now: now, timeZone: timeZone))" }
        lines.append(line)
    }
    return lines
}

func codexLines(_ usage: CodexUsage, now: Date, timeZone: TimeZone = .current) -> [String] {
    var lines: [String] = [usage.primary, usage.secondary].compactMap { window in
        guard let window else { return nil }
        var line = "\(window.label) \(Int(window.usedPercent))%"
        if let reset = window.resetAt { line += " · resets \(formatReset(reset, now: now, timeZone: timeZone))" }
        return line
    }
    if let spend = usage.spend {
        var details: [String] = []
        if let used = spend.used, let limit = spend.limit {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.locale = Locale(identifier: "en_US")
            formatter.maximumFractionDigits = 2
            func amount(_ value: Double) -> String {
                formatter.string(from: NSNumber(value: value)) ?? String(value)
            }
            let unit = spend.unit == "credit" ? "credits" : (spend.unit ?? "units")
            var line = "\(amount(used)) of \(amount(limit)) \(unit)"
            if let remaining = spend.remaining { line += " · \(amount(remaining)) left" }
            details.append(line)
        }
        if let reset = spend.resetAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US")
            formatter.timeZone = timeZone
            formatter.dateFormat = "MMM d, h:mm a"
            details.append("Resets in \(daysUntil(reset, from: now)) days (\(formatter.string(from: reset)))")
        }
        lines.insert(contentsOf: details, at: 0)
    }
    if lines.isEmpty {
        lines.append(usage.unlimitedCredits ? "Unlimited credits, no rate limits" : "No rate limits reported")
    }
    if usage.limitReached { lines.append("Limit reached") }
    return lines
}

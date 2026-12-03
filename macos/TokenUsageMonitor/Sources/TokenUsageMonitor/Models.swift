import Foundation
import CoreFoundation

enum QuotaRefreshPolicy {
    static func isAuthenticationFailure(_ errors: [Error]) -> Bool {
        errors.contains {
            let text = $0.localizedDescription.lowercased()
            return ["401", "unauthorized", "token_expired", "authentication token has expired"].contains { text.contains($0) }
        }
    }

    static func shouldReconnect(failures: Int, errors: [Error]) -> Bool {
        failures >= 3 || isAuthenticationFailure(errors) || errors.contains {
            if let error = $0 as? MonitorError, case .processEnded = error { return true }
            return false
        }
    }

    static func windows(from limits: [String: Any]) -> [RateWindow] {
        let groups: [String: Any]
        if let value = limits.dictionary("rateLimitsByLimitId") { groups = value }
        else if let value = limits.dictionary("rateLimits") { groups = [value.string("limitId") ?? "codex": value] }
        else { return [] }
        var result: [RateWindow] = []
        for (id, raw) in groups {
            guard let group = raw as? [String: Any] else { continue }
            for name in ["primary", "secondary"] {
                guard let item = group.dictionary(name), let percent = item["usedPercent"] as? NSNumber,
                      CFGetTypeID(percent) != CFBooleanGetTypeID(), percent.doubleValue.isFinite,
                      percent.doubleValue >= 0, percent.doubleValue <= 100 else { continue }
                result.append(RateWindow(limitID: group.string("limitId") ?? id, limitName: group.string("limitName"),
                    windowName: name, usedPercent: percent.doubleValue, durationMinutes: item.integer("windowDurationMins"),
                    resetsAt: item.integer("resetsAt").map { Date(timeIntervalSince1970: TimeInterval($0)) }))
            }
        }
        return result.sorted {
            if ($0.limitID == "codex") != ($1.limitID == "codex") { return $0.limitID == "codex" }
            return $0.id < $1.id
        }
    }
}

struct AccountSummary: Codable, Equatable {
    var lifetimeTokens: Int?
    var peakDailyTokens: Int?
    var currentStreakDays: Int?
    var longestStreakDays: Int?
}

enum SubscriptionRenewal {
    static func remainingDays(until date: Date, now: Date = Date(), calendar: Calendar = .current) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    static func status(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let days = remainingDays(until: date, now: now, calendar: calendar)
        if days < 0 { return "日期已过，请更新" }
        return days == 0 ? "今天续费" : "剩余 \(days) 天"
    }
}

struct DailyUsage: Codable, Identifiable, Equatable {
    var date: String
    var tokens: Int
    var id: String { date }
}

struct TrendDay: Identifiable, Equatable {
    let date: String
    let tokens: Int?
    var id: String { date }

    static func fortnight(_ buckets: [DailyUsage], ending now: Date = Date(), timeZone: TimeZone = .current) -> [Self] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        var byDate: [String: Int] = [:]
        for bucket in buckets where bucket.tokens >= 0 { byDate[bucket.date] = bucket.tokens }
        return (-13...0).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let key = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
            return Self(date: key, tokens: byDate[key])
        }
    }
}

struct AppUpdateInfo: Equatable {
    var version: String
    var pageURL: URL
    var downloadURL: URL?
}

enum MenuQuotaSource: String, CaseIterable, Identifiable {
    case codex
    case openAI
    case deepSeek
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .codex: return "Codex 周额度"
        case .openAI: return "OpenAI API"
        case .deepSeek: return "DeepSeek API"
        case .custom: return "自定义 API 渠道"
        }
    }
}

struct APIQuotaSummary: Identifiable, Equatable {
    var provider: String
    var usedTokens: Int
    var budgetTokens: Int?
    var customName: String? = nil
    var id: String { provider }

    var remainingTokens: Int? {
        budgetTokens.map { max(0, $0 - usedTokens) }
    }

    var remainingPercent: Double? {
        guard let budgetTokens, budgetTokens > 0 else { return nil }
        return max(0, min(100, Double(budgetTokens - usedTokens) / Double(budgetTokens) * 100))
    }

    var displayName: String {
        if let customName, !customName.isEmpty { return customName }
        switch provider.lowercased() {
        case "openai": return "OpenAI API"
        case "deepseek": return "DeepSeek API"
        default: return provider
        }
    }
}

struct APIChannel: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var budget: Int?

    static func parseBudget(_ value: String) -> Int? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: "^[0-9]+$", options: .regularExpression) != nil,
              let number = Int(trimmed), number > 0 else { return nil }
        return number
    }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64 && value.range(of: "^[a-z0-9][a-z0-9_-]*$", options: .regularExpression) != nil
    }
}

struct APIActivity: Equatable {
    var count: Int
    var totalTokens: Int
    var lastReceivedAt: Date
}

struct ContextSnapshot: Decodable, Equatable {
    var threadId: String
    var tokens: Int?
    var window: Int?
    var capturedAt: Date?
    var source: String
    var error: String?

    var percent: Double? {
        guard error == nil, let tokens, tokens >= 0, let window, window > 0 else { return nil }
        return Double(tokens) / Double(window) * 100
    }

    var eventTimeLabel: String {
        switch error {
        case nil: return "任务最近实测上报"
        case "context_reset": return "上下文重置记录"
        case "context_estimated": return "估计值上报"
        default: return "任务最近事件"
        }
    }

    var unavailableReason: String {
        switch error {
        case "context_reset": return "上下文已压缩或重置，等待下一次实测上报"
        case "context_estimated": return "目前只有估计值，等待下一次实测上报"
        case "usage_not_found": return "此任务尚无上下文用量上报"
        case "usage_not_in_tail": return "最近的日志中没有用量上报，等待下一次实测"
        case "rollout_missing", "rollout_unavailable": return "此任务的本地日志暂不可读"
        case "read_failed": return "上下文读取失败，正在重试；不会继续展示旧任务数据"
        default: return "暂未取得可用的上下文统计；不会用任务累计值代替"
        }
    }
}

struct TaskUsageRecord: Codable, Identifiable, Equatable {
    static func historyQuery(withRolloutPath: Bool = false) -> String {
        """
        SELECT id,
               SUBSTR(COALESCE(NULLIF(TRIM(name), ''), '未命名任务 ' || SUBSTR(id, 1, 8)), 1, 280) AS title,
               tokens_used AS tokens,
               created_at AS createdAt,
               updated_at AS updatedAt,
               NULLIF(model, '') AS model,
               archived, \(withRolloutPath ? "rollout_path" : "NULL")
        FROM threads
        WHERE tokens_used > 0
          AND thread_source = 'user'
          AND agent_role IS NULL
          AND id NOT IN (SELECT child_thread_id FROM thread_spawn_edges)
        ORDER BY updated_at DESC, id ASC
        LIMIT 100;
        """
    }

    var id: String
    var title: String
    var tokens: Int
    var createdAt: Date
    var updatedAt: Date
    var model: String?
    var archived: Bool

    var displayTitle: String {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "未命名任务" : cleaned
    }
}

struct TaskRecordsCache: Codable {
    var version: Int = 2
    var records: [TaskUsageRecord]
}

struct ContextTaskSelection {
    private(set) var pinnedID: String?
    private(set) var revision = 0

    static func normalized(_ records: [TaskUsageRecord]) -> [TaskUsageRecord] {
        var seen = Set<String>()
        return records.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            if $0.id != $1.id { return $0.id < $1.id }
            return $0.tokens > $1.tokens
        }.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    static func latest(in records: [TaskUsageRecord]) -> TaskUsageRecord? {
        records.first { !$0.archived }
    }

    func selected(in records: [TaskUsageRecord]) -> TaskUsageRecord? {
        if let pinnedID { return records.first { $0.id == pinnedID } }
        return Self.latest(in: records)
    }

    func history(in records: [TaskUsageRecord]) -> [TaskUsageRecord] {
        let selectedID = selected(in: records)?.id
        return records.filter { $0.id != selectedID }
    }

    mutating func select(_ id: String?) { pinnedID = id; revision += 1 }

    mutating func reconcile(with records: [TaskUsageRecord]) {
        if let pinnedID, !records.contains(where: { $0.id == pinnedID }) { select(nil) }
    }

    mutating func beginRead() -> Int { revision += 1; return revision }

    func accepts(_ request: Int, threadID: String, records: [TaskUsageRecord]) -> Bool {
        request == revision && selected(in: records)?.id == threadID
    }
}

struct TaskPickerResults {
    let active: [TaskUsageRecord]
    let archived: [TaskUsageRecord]
    let matches: [TaskUsageRecord]
    let searching: Bool

    init(history: [TaskUsageRecord], search: String) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        searching = !query.isEmpty
        active = history.filter { !$0.archived }
        archived = history.filter(\.archived)
        matches = searching ? history.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        } : []
    }
}

struct APIUsageRecord: Codable, Identifiable, Equatable {
    var id: Int
    var capturedAt: Date
    var provider: String
    var model: String
    var taskName: String?
    var inputTokens: Int
    var cachedInputTokens: Int
    var outputTokens: Int
    var reasoningTokens: Int
    var totalTokens: Int
    var source: String = "response"

    var displayTaskName: String {
        guard let taskName, !taskName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "API 调用"
        }
        return taskName
    }
}

struct RateWindow: Codable, Identifiable, Equatable {
    var limitID: String
    var limitName: String?
    var windowName: String
    var usedPercent: Double
    var durationMinutes: Int?
    var resetsAt: Date?

    var id: String { "\(limitID)-\(windowName)" }

    var remainingPercent: Double {
        min(100, max(0, 100 - usedPercent))
    }

    var displayName: String {
        if let limitName, !limitName.isEmpty { return limitName }
        if limitID == "codex" { return windowName == "primary" ? "Codex 周额度" : "Codex 次级额度" }
        return limitID.replacingOccurrences(of: "_", with: " ")
    }
}

struct UsageSnapshot: Codable, Equatable {
    var capturedAt: Date
    var account: AccountSummary?
    var dailyUsage: [DailyUsage]
    var rateWindows: [RateWindow]
    var availableResetCredits: Int
    // Optional for old cache compatibility. Counts without expiry evidence are not live cards.
    var resetCreditExpirations: [Date]? = nil

    func availableResetCreditCount(at now: Date = Date()) -> Int {
        resetCreditExpirations?.filter { $0 > now }.count ?? 0
    }

    func hasFreshQuota(at date: Date = Date()) -> Bool {
        !rateWindows.isEmpty && date.timeIntervalSince(capturedAt) >= 0 && date.timeIntervalSince(capturedAt) <= 90
    }

    static func refreshed(
        usage: [String: Any],
        limits: [String: Any],
        fallback: UsageSnapshot, now: Date = Date()
    ) -> UsageSnapshot {
        let summaryObject = usage.dictionary("summary")
        let account = summaryObject.map {
            AccountSummary(
                lifetimeTokens: $0.integer("lifetimeTokens"),
                peakDailyTokens: $0.integer("peakDailyTokens"),
                currentStreakDays: $0.integer("currentStreakDays"),
                longestStreakDays: $0.integer("longestStreakDays")
            )
        } ?? fallback.account
        let parsedDays = usage.array("dailyUsageBuckets").compactMap { item -> DailyUsage? in
            guard let date = item.string("startDate"), let tokens = item.integer("tokens") else { return nil }
            return DailyUsage(date: date, tokens: tokens)
        }.sorted { $0.date < $1.date }
        let days = usage["dailyUsageBuckets"] is [[String: Any]] ? parsedDays : fallback.dailyUsage

        let parsedWindows = QuotaRefreshPolicy.windows(from: limits)
        let validQuota = !parsedWindows.isEmpty
        let windows = validQuota ? parsedWindows : fallback.rateWindows
        var expirations = fallback.resetCreditExpirations
        if validQuota, let metadata = limits.dictionary("rateLimitResetCredits") {
            if metadata.integer("availableCount") == 0 {
                expirations = []
            } else if let reported = metadata["credits"] as? [[String: Any]],
                      metadata.integer("availableCount") == nil ||
                        metadata.integer("availableCount") == reported.filter({ $0.string("status") == "available" }).count {
                expirations = reported.compactMap { credit in
                    guard credit.string("status") == "available", let expiry = credit.integer("expiresAt") else { return nil }
                    return Date(timeIntervalSince1970: TimeInterval(expiry))
                }
            }
        }
        let resetCredits = expirations?.filter { $0 > now }.count ?? 0
        return UsageSnapshot(
            capturedAt: validQuota ? now : fallback.capturedAt,
            account: account,
            dailyUsage: days,
            rateWindows: windows,
            availableResetCredits: resetCredits,
            resetCreditExpirations: expirations
        )
    }


    static let empty = UsageSnapshot(
        capturedAt: .distantPast,
        account: nil,
        dailyUsage: [],
        rateWindows: [],
        availableResetCredits: 0
    )
}

enum MonitorConnectionState: Equatable {
    case starting
    case connected(String)
    case cached
    case retrying
    case stopped

    static func disconnected(hasCache: Bool) -> Self { hasCache ? .cached : .retrying }

    var label: String {
        switch self {
        case .starting: return "正在读取账号额度"
        case .connected: return "账号额度已更新"
        case .cached: return "账号额度待重连 · 显示上次数据"
        case .retrying: return "账号额度待重连"
        case .stopped: return "额度监测已停止"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

enum MonitorError: LocalizedError {
    case codexNotFound
    case processEnded
    case invalidResponse
    case timeout(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .codexNotFound:
            return "未找到 Codex CLI。请先安装或打开 Codex。"
        case .processEnded:
            return "Codex 用量服务已退出。"
        case .invalidResponse:
            return "Codex 返回了无法识别的数据。"
        case .timeout(let method):
            return "请求超时：\(method)"
        case .server(let message):
            return message
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    func dictionary(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func array(_ key: String) -> [[String: Any]] { self[key] as? [[String: Any]] ?? [] }

    func integer(_ key: String) -> Int? {
        if let value = self[key] as? Int { return value }
        if let value = self[key] as? NSNumber { return value.intValue }
        return nil
    }

    func double(_ key: String) -> Double? {
        if let value = self[key] as? Double { return value }
        if let value = self[key] as? NSNumber { return value.doubleValue }
        return nil
    }

    func string(_ key: String) -> String? { self[key] as? String }
}

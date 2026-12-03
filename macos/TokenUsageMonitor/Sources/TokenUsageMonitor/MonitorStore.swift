import AppKit
import Foundation
import UserNotifications

final class MonitorStore: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot
    @Published private(set) var taskRecords: [TaskUsageRecord]
    @Published private(set) var apiRecords: [APIUsageRecord] = []
    @Published private(set) var apiMonitorAvailable = false
    @Published private(set) var apiReceiverEnabled: Bool
    @Published private(set) var connectionState: MonitorConnectionState = .starting
    @Published private(set) var lastError: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isRefreshingTasks = false
    @Published private(set) var tasksReadAt: Date?
    @Published private(set) var taskReadError: String?
    @Published private(set) var apiReadError: String?
    @Published private(set) var apiReadAt: Date?
    @Published private(set) var apiActivity: [String: APIActivity] = [:]
    @Published private(set) var contextSnapshot: ContextSnapshot?
    @Published private(set) var contextSelection = ContextTaskSelection()
    @Published private(set) var isRefreshingContext = false
    @Published private(set) var contextReadAt: Date?
    @Published private(set) var subscriptionAnchor: CalendarDate?
    var subscriptionRenewalDate: Date? { subscriptionAnchor?.date(in: .current) }
    var selectedContextTask: TaskUsageRecord? { contextSelection.selected(in: taskRecords) }
    var contextHistory: [TaskUsageRecord] { contextSelection.history(in: taskRecords) }
    @Published private(set) var apiChannels: [APIChannel] = []
    @Published var selectedAPIChannel: String {
        didSet { defaults.set(selectedAPIChannel, forKey: "api.selectedChannel"); updateLocalPolling() }
    }
    @Published private(set) var availableUpdate: AppUpdateInfo?
    @Published private(set) var updateStatus = "尚未检查更新"
    @Published private(set) var isCheckingForUpdates = false
    @Published var automaticallyChecksForUpdates: Bool {
        didSet { defaults.set(automaticallyChecksForUpdates, forKey: Keys.automaticUpdateChecks) }
    }
    @Published var openAIBudgetText: String {
        didSet { defaults.set(openAIBudgetText, forKey: Keys.openAIBudget) }
    }
    @Published var deepSeekBudgetText: String {
        didSet { defaults.set(deepSeekBudgetText, forKey: Keys.deepSeekBudget) }
    }
    @Published var menuQuotaSource: MenuQuotaSource {
        didSet { defaults.set(menuQuotaSource.rawValue, forKey: Keys.menuQuotaSource); updateLocalPolling() }
    }
    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Keys.notificationsEnabled) }
    }
    @Published var thresholdText: String {
        didSet { defaults.set(thresholdText, forKey: Keys.thresholds) }
    }
    @Published var resetWarningMinutes: Int {
        didSet { defaults.set(resetWarningMinutes, forKey: Keys.resetWarningMinutes) }
    }

    private enum Keys {
        static let notificationsEnabled = "notifications.enabled"
        static let thresholds = "notifications.remainingThresholds"
        static let resetWarningMinutes = "notifications.resetWarningMinutes"
        static let notifiedResetPrefix = "monitor.notifiedReset."
        static let automaticUpdateChecks = "updates.automaticCheck"
        static let openAIBudget = "apiBudget.openai"
        static let deepSeekBudget = "apiBudget.deepseek"
        static let menuQuotaSource = "menu.quotaSource"
    }

    private let defaults: UserDefaults
    private let worker = DispatchQueue(label: "token-monitor.collector", qos: .utility)
    private let taskWorker = DispatchQueue(label: "token-monitor.local-records", qos: .utility)
    private let contextWorker = DispatchQueue(label: "token-monitor.context", qos: .userInitiated)
    enum DetailPanel { case mainWindow, menuPopover }
    private var visiblePanels: Set<DetailPanel> = []
    private(set) var detailGeneration = 0
    private enum APIReadDemand: Equatable { case none, budget(String), details }
    private var apiDetailPanels: Set<DetailPanel> = []
    private var apiDemand: APIReadDemand = .none
    private var apiGeneration = 0
    private var apiReadInFlight = false
    private let receiverWorker = DispatchQueue(label: "token-monitor.api-receiver", qos: .utility)
    private let receiverKey = DispatchSpecificKey<Bool>()
    private let apiPort: Int
    private let taskDatabase = TaskDatabase()
    private var rolloutPaths: [String: String] = [:]
    private var lastContextStamp: FileStamp?
    private var usageDetailPanels = Set<DetailPanel>()
    private var historyVisible = false  // worker queue
    private var lastHistoryRead = Date.distantPast
    private var taskPollInFlight = false
    private var manualTaskPending = false
    private var contextReadPending = false
    private let workerKey = DispatchSpecificKey<Bool>()
    private var timer: DispatchSourceTimer?
    private var taskTimer: DispatchSourceTimer?
    private var client: AppServerClient?
    private var apiServerProcess: Process?
    private var consecutiveQuotaFailures = 0
    private let dataDirectory: URL
    private let snapshotURL: URL
    private let taskRecordsURL: URL
    private let notificationDelegate = NotificationDelegate()
    private var stopped = false
    private var terminationObserver: NSObjectProtocol?
    private var updateCheckTask: URLSessionDataTask?

    init(storageDirectory: URL? = nil, apiPort: Int = 47821, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.apiPort = apiPort
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        dataDirectory = storageDirectory ?? support.appendingPathComponent("Token Usage Monitor", isDirectory: true)
        snapshotURL = dataDirectory.appendingPathComponent("menu-snapshot.json")
        subscriptionAnchor = SubscriptionPreferences(defaults: defaults).loadAnchor()
        taskRecordsURL = dataDirectory.appendingPathComponent("task-usage.json")
        let preferenceKey = "api.receiver.enabled"
        if let saved = defaults.object(forKey: preferenceKey) as? Bool {
            apiReceiverEnabled = saved
        } else {
            // Decide before creating any new desktop state. An MCP-only SQLite
            // database can exist before the desktop app has ever been opened.
            let legacyReceiver = [snapshotURL, taskRecordsURL, dataDirectory.appendingPathComponent("menu-monitor.log")]
                .contains { FileManager.default.fileExists(atPath: $0.path) }
                || defaults.object(forKey: Keys.menuQuotaSource) != nil || defaults.object(forKey: "api.channels") != nil
                || Self.hasPreviousAPIRecords(in: dataDirectory)
            apiReceiverEnabled = legacyReceiver
            defaults.set(legacyReceiver, forKey: preferenceKey)
        }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDirectory.path)

        if let data = try? Data(contentsOf: snapshotURL),
           let saved = try? JSONDecoder().decode(UsageSnapshot.self, from: data) {
            snapshot = saved
        } else {
            snapshot = .empty
        }
        if let data = try? Data(contentsOf: taskRecordsURL),
           let saved = try? JSONDecoder().decode(TaskRecordsCache.self, from: data), saved.version == 2 {
            taskRecords = ContextTaskSelection.normalized(saved.records)
        } else {
            taskRecords = []
        }
        notificationsEnabled = defaults.object(forKey: Keys.notificationsEnabled) as? Bool ?? true
        thresholdText = defaults.string(forKey: Keys.thresholds) ?? "20, 5, 0"
        let storedWarning = defaults.integer(forKey: Keys.resetWarningMinutes)
        resetWarningMinutes = storedWarning == 0 ? 30 : storedWarning
        automaticallyChecksForUpdates = defaults.object(forKey: Keys.automaticUpdateChecks) as? Bool ?? true
        openAIBudgetText = defaults.string(forKey: Keys.openAIBudget) ?? ""
        deepSeekBudgetText = defaults.string(forKey: Keys.deepSeekBudget) ?? ""
        menuQuotaSource = MenuQuotaSource(rawValue: defaults.string(forKey: Keys.menuQuotaSource) ?? "") ?? .codex
        selectedAPIChannel = defaults.string(forKey: "api.selectedChannel") ?? ""
        if let data = defaults.data(forKey: "api.channels"),
           let saved = try? JSONDecoder().decode([APIChannel].self, from: data) { apiChannels = saved }
        receiverWorker.setSpecific(key: receiverKey, value: true)
        worker.setSpecific(key: workerKey, value: true)
        UNUserNotificationCenter.current().delegate = notificationDelegate
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.stop() }
    }

    deinit {
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        stop()
    }

    var primaryWindow: RateWindow? {
        snapshot.rateWindows.first(where: { $0.limitID == "codex" && $0.windowName == "primary" })
            ?? snapshot.rateWindows.first
    }

    var menuTitle: String {
        guard let remaining = menuBarRemainingPercent else { return "--%" }
        return "\(Int(remaining.rounded()))%"
    }

    var menuBarRemainingPercent: Double? {
        switch menuQuotaSource {
        case .codex:
            guard quotaIsCurrent, let window = primaryWindow,
                  window.resetsAt.map({ $0 > Date() }) ?? true else { return nil }
            return window.remainingPercent
        case .openAI: return apiActivity["openai"] == nil ? nil : apiQuota(for: "openai").remainingPercent
        case .deepSeek: return apiActivity["deepseek"] == nil ? nil : apiQuota(for: "deepseek").remainingPercent
        case .custom:
            guard !selectedAPIChannel.isEmpty, apiActivity[selectedAPIChannel] != nil else { return nil }
            return apiQuota(for: selectedAPIChannel).remainingPercent
        }
    }

    var quotaIsCurrent: Bool { connectionState.isConnected && snapshot.hasFreshQuota() }

    var menuQuotaLabel: String {
        if menuQuotaSource == .codex { return menuQuotaSource.label }
        let title = menuQuotaSource == .custom ? (apiChannels.first { $0.id == selectedAPIChannel }?.name ?? "自定义 API 渠道") : menuQuotaSource.label
        return "\(title) 本地预算"
    }

    func saveChannel(id: String, name: String, budgetText: String) -> String? {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard APIChannel.validID(key), !["openai", "deepseek"].contains(key) else {
            return "渠道标识请用 1–64 位小写字母、数字、连字符或下划线；不要使用 openai/deepseek"
        }
        guard !title.isEmpty, title.count <= 64 else { return "请填写 1–64 字的渠道名称" }
        let budgetValue = budgetText.trimmingCharacters(in: .whitespacesAndNewlines)
        let budget = APIChannel.parseBudget(budgetValue)
        guard budgetValue.isEmpty || (budget != nil && budget! > 0) else { return "总预算请填写正整数，或留空" }
        let item = APIChannel(id: key, name: title, budget: budget)
        var channels = apiChannels
        if let index = channels.firstIndex(where: { $0.id == key }) { channels[index] = item }
        else { channels.append(item) }
        guard let data = try? JSONEncoder().encode(channels) else { return "渠道配置未能保存" }
        defaults.set(data, forKey: "api.channels")
        apiChannels = channels
        if selectedAPIChannel.isEmpty { selectedAPIChannel = key }
        return nil
    }

    func ingestionExample(provider: String) -> String {
        // Deliberately a template, not fabricated usage that is sent to the listener.
        """
        {"provider":"\(provider)","model":"填写响应中的模型名","request_id":"填写唯一响应ID","source":"response","usage":{"input_tokens":120,"output_tokens":30,"total_tokens":150}}
        """
    }

    func removeChannel(_ id: String) {
        let channels = apiChannels.filter { $0.id != id }
        guard let data = try? JSONEncoder().encode(channels) else { return }
        defaults.set(data, forKey: "api.channels")
        apiChannels = channels
        if selectedAPIChannel == id { selectedAPIChannel = channels.first?.id ?? "" }
    }

    var apiQuotaSummaries: [APIQuotaSummary] {
        var providers = Set(apiActivity.keys)
        if let menuAPIProvider { providers.insert(menuAPIProvider) }
        if parseTokenBudget(openAIBudgetText) != nil { providers.insert("openai") }
        if parseTokenBudget(deepSeekBudgetText) != nil { providers.insert("deepseek") }
        providers.formUnion(apiChannels.map(\.id))
        let preferred = ["openai", "deepseek"]
        return providers.sorted {
            (preferred.firstIndex(of: $0) ?? Int.max, $0) < (preferred.firstIndex(of: $1) ?? Int.max, $1)
        }.map { apiQuota(for: $0) }
    }

    func apiQuota(for provider: String) -> APIQuotaSummary {
        let normalized = provider.lowercased()
        let budgetText: String?
        switch normalized {
        case "openai": budgetText = openAIBudgetText
        case "deepseek": budgetText = deepSeekBudgetText
        default: budgetText = apiChannels.first { $0.id == normalized }?.budget.map(String.init)
        }
        let budget = budgetText.flatMap(parseTokenBudget)
        return APIQuotaSummary(
            provider: normalized,
            usedTokens: apiActivity[normalized]?.totalTokens ?? 0,
            budgetTokens: budget,
            customName: apiChannels.first { $0.id == normalized }?.name
        )
    }

    private func parseTokenBudget(_ value: String) -> Int? {
        APIChannel.parseBudget(value)
    }

    var thresholds: [Int] {
        let parsed = thresholdText
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " })
            .compactMap { Int($0) }
            .filter { (0...99).contains($0) }
        return Array(Set(parsed)).sorted(by: >)
    }

    func start() {
        guard timer == nil else { return }
        stopped = false
        if automaticallyChecksForUpdates { checkForUpdates() }
        if notificationsEnabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now(), repeating: 30)
        timer.setEventHandler { [weak self] in self?.collect() }
        self.timer = timer
        timer.resume()

        updateLocalPolling()
        if apiReceiverEnabled { receiverWorker.async { [weak self] in self?.startAPIUsageServer() } }
    }

    func setPanel(_ panel: DetailPanel, visible: Bool) {
        let wasEmpty = visiblePanels.isEmpty
        if visible {
            guard visiblePanels.insert(panel).inserted else { return }
        } else {
            guard visiblePanels.remove(panel) != nil else { return }
        }
        updateHistoryDemand()
        if wasEmpty != visiblePanels.isEmpty {
            detailGeneration += 1
            contextReadPending = false
            lastContextStamp = nil
            _ = contextSelection.beginRead()
            contextSnapshot = nil
            contextReadAt = nil
            updateLocalPolling()
        } else if visible {
            updateAPIReadDemand()
            refreshTasks()
        } else {
            updateAPIReadDemand()
        }
    }

    var menuAPIProvider: String? {
        switch menuQuotaSource {
        case .codex: return nil
        case .openAI: return "openai"
        case .deepSeek: return "deepseek"
        case .custom: return APIChannel.validID(selectedAPIChannel) ? selectedAPIChannel : nil
        }
    }

    private func updateLocalPolling() {
        taskTimer?.cancel()
        taskTimer = nil
        updateAPIReadDemand()
        guard !stopped, !visiblePanels.isEmpty || menuAPIProvider != nil else { return }
        refreshLocalUsage(force: true)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.refreshLocalUsage() }
        taskTimer = timer
        timer.resume()
    }

    private func refreshLocalUsage(force: Bool = false) {
        guard !stopped else { return }
        if !visiblePanels.isEmpty {
            refreshTasks(force: force)
            return
        }
        refreshAPIUsage()
    }

    func setUsageDetails(_ panel: DetailPanel, expanded: Bool) {
        if expanded { usageDetailPanels.insert(panel) } else { usageDetailPanels.remove(panel) }
        updateHistoryDemand()
    }

    private func updateHistoryDemand() {
        let visible = !visiblePanels.isDisjoint(with: usageDetailPanels)
        worker.async { [weak self] in
            guard let self, self.historyVisible != visible else { return }
            self.historyVisible = visible
            if visible { self.collect(refreshHistory: true) }
        }
    }

    func setAPIDetails(_ panel: DetailPanel, expanded: Bool) {
        if expanded { apiDetailPanels.insert(panel) } else { apiDetailPanels.remove(panel) }
        updateAPIReadDemand()
    }

    private func updateAPIReadDemand() {
        let demand: APIReadDemand = !visiblePanels.isDisjoint(with: apiDetailPanels)
            ? .details : menuAPIProvider.map(APIReadDemand.budget) ?? .none
        guard demand != apiDemand else { return }
        apiDemand = demand
        apiGeneration += 1
        apiRecords = []
        apiReadAt = nil
        apiReadError = nil
        refreshAPIUsage()
    }

    private func refreshAPIUsage() {
        guard !stopped, !apiReadInFlight, apiDemand != .none else { return }
        let demand = apiDemand
        let generation = apiGeneration
        let checkListener = apiReceiverEnabled && demand == .details
        apiReadInFlight = true
        taskWorker.async { [weak self] in
            guard let self else { return }
            let result = Result { () -> ([String: APIActivity], [APIUsageRecord]) in
                if case .budget(let provider) = demand { return (try self.readAPIActivity(provider: provider), []) }
                return (try self.readAPIActivity(), try self.readAPIUsageRecords())
            }
            let healthy = checkListener ? self.isAPIUsageServerHealthy() : nil
            DispatchQueue.main.async {
                self.apiReadInFlight = false
                guard !self.stopped else { return }
                guard generation == self.apiGeneration else { self.refreshAPIUsage(); return }
                if let healthy, self.apiReceiverEnabled { self.apiMonitorAvailable = healthy }
                switch result {
                case .success(let (activity, rows)):
                    if case .budget(let provider) = demand {
                        if self.apiActivity[provider] != activity[provider] { self.apiActivity[provider] = activity[provider] }
                    } else {
                        self.apiActivity = activity
                        self.apiRecords = rows
                        self.apiReadAt = Date()
                        self.apiReadError = nil
                    }
                case .failure:
                    if demand == .details { self.apiReadError = "未能读取 API 明细，请稍后刷新。" }
                }
            }
        }
    }

    func setAPIReceiverEnabled(_ enabled: Bool) {
        guard enabled != apiReceiverEnabled else { return }
        apiReceiverEnabled = enabled
        defaults.set(enabled, forKey: "api.receiver.enabled")
        apiMonitorAvailable = false
        receiverWorker.async { [weak self] in
            if enabled { self?.startAPIUsageServer() } else { self?.stopAPIUsageServer() }
        }
    }

    private func stopAPIUsageServer() {
        guard let process = apiServerProcess else { return }
        apiServerProcess = nil
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }

    func stop() {
        stopped = true
        timer?.cancel()
        timer = nil
        taskTimer?.cancel()
        taskTimer = nil
        updateCheckTask?.cancel()
        updateCheckTask = nil
        if DispatchQueue.getSpecific(key: receiverKey) == true { stopAPIUsageServer() }
        else { receiverWorker.sync { stopAPIUsageServer() } }
        let closeClient = { [weak self] in
            self?.client?.close()
            self?.client = nil
        }
        if DispatchQueue.getSpecific(key: workerKey) == true { closeClient() }
        else { worker.sync(execute: closeClient) }
        DispatchQueue.main.async { [weak self] in self?.connectionState = .stopped }
    }

    func refresh() {
        refreshTasks()
        guard !isRefreshing else { return }
        isRefreshing = true
        worker.async { [weak self] in
            self?.collect(forceReconnect: true)
        }
    }

    func updateNotificationPermissionIfNeeded() {
        guard notificationsEnabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func openDataFolder() {
        NSWorkspace.shared.open(dataDirectory)
    }

    func checkForUpdates() {
        guard !isCheckingForUpdates,
              let url = URL(string: "https://github.com/w93139/token-usage-monitor/releases.atom") else { return }
        isCheckingForUpdates = true
        updateStatus = "正在检查更新…"

        var request = URLRequest(url: url)
        request.setValue("TokenMonitor-macOS", forHTTPHeaderField: "User-Agent")
        request.setValue("application/atom+xml", forHTTPHeaderField: "Accept")
        updateCheckTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCheckingForUpdates = false
                self.updateCheckTask = nil
                if let error {
                    self.updateStatus = "检查失败：\(error.localizedDescription)"
                    return
                }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data,
                      let feed = String(data: data, encoding: .utf8),
                      let pageURL = self.firstReleaseURL(in: feed) else {
                    self.updateStatus = "暂时无法读取 GitHub 版本信息"
                    return
                }

                let remoteVersion = pageURL.lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
                if self.isVersion(remoteVersion, newerThan: currentVersion) {
                    self.availableUpdate = AppUpdateInfo(version: remoteVersion, pageURL: pageURL, downloadURL: nil)
                    self.updateStatus = "发现新版本 \(remoteVersion)"
                } else {
                    self.availableUpdate = nil
                    self.updateStatus = "当前已是最新版（\(currentVersion)）"
                }
            }
        }
        updateCheckTask?.resume()
    }

    private func firstReleaseURL(in feed: String) -> URL? {
        let marker = "href=\"https://github.com/w93139/token-usage-monitor/releases/tag/"
        guard let markerRange = feed.range(of: marker) else { return nil }
        let remainder = feed[markerRange.upperBound...]
        guard let end = remainder.firstIndex(of: "\"") else { return nil }
        return URL(string: "https://github.com/w93139/token-usage-monitor/releases/tag/" + String(remainder[..<end]))
    }

    func openAvailableUpdate() {
        guard let update = availableUpdate else { return }
        NSWorkspace.shared.open(update.downloadURL ?? update.pageURL)
    }

    private func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let left = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let right = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let lhs = index < left.count ? left[index] : 0
            let rhs = index < right.count ? right[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    private func collect(forceReconnect: Bool = false, refreshHistory: Bool = false) {
        guard !stopped else { return }
        do {
            if forceReconnect { client?.close(); client = nil }
            if client == nil {
                let newClient = AppServerClient(logURL: dataDirectory.appendingPathComponent("menu-monitor.log"))
                newClient.onNotification = { [weak self] method, _ in
                    if method == "account/rateLimits/updated" {
                        self?.worker.async { self?.collect(forceReconnect: false) }
                    }
                }
                _ = try newClient.connect()
                client = newClient
            }
            guard let client else { throw MonitorError.processEnded }

            var usage: [String: Any] = [:]
            var limits: [String: Any] = [:]
            var usageError: Error?
            var limitsError: Error?
            do { limits = try client.request(method: "account/rateLimits/read", timeout: 20) } catch { limitsError = error }
            if historyVisible && (refreshHistory || forceReconnect || Date().timeIntervalSince(lastHistoryRead) >= 300) {
                do {
                    usage = try client.request(method: "account/usage/read", timeout: 20)
                    lastHistoryRead = Date()
                } catch { usageError = error }
            }

            let validQuota = !QuotaRefreshPolicy.windows(from: limits).isEmpty
            if !validQuota && limitsError == nil { limitsError = MonitorError.invalidResponse }
            let errors = [usageError, limitsError].compactMap { $0 }
            consecutiveQuotaFailures = validQuota ? 0 : consecutiveQuotaFailures + 1
            if QuotaRefreshPolicy.shouldReconnect(failures: consecutiveQuotaFailures, errors: errors) {
                client.close()
                self.client = nil
            }
            let quotaFailure = QuotaRefreshPolicy.isAuthenticationFailure(errors)
                ? "额度连接的登录状态已失效，正在重新连接；持续失败时请在 ChatGPT 中重新登录。"
                : "未取得新的账号额度，将自动重试。"

            guard !usage.isEmpty || !limits.isEmpty else {
                let hasCachedQuota = !snapshot.rateWindows.isEmpty
                DispatchQueue.main.async {
                    self.lastError = quotaFailure
                    self.isRefreshing = false
                    self.connectionState = .disconnected(hasCache: hasCachedQuota)
                }
                return
            }

            let updated = UsageSnapshot.refreshed(usage: usage, limits: limits, fallback: snapshot)
            let previous = snapshot
            persist(updated)
            if validQuota { evaluateAlerts(previous: previous, current: updated) }
            DispatchQueue.main.async {
                self.snapshot = updated
                self.lastError = validQuota
                    ? nil
                    : quotaFailure
                self.isRefreshing = false
                self.connectionState = validQuota
                    ? .connected(client.connectionMode ?? "已连接")
                    : .disconnected(hasCache: !updated.rateWindows.isEmpty)
            }
        } catch {
            client?.close()
            client = nil
            consecutiveQuotaFailures += 1
            let hasCachedQuota = !snapshot.rateWindows.isEmpty
            DispatchQueue.main.async {
                self.lastError = self.friendlyConnectionError(error)
                self.isRefreshing = false
                self.connectionState = .disconnected(hasCache: hasCachedQuota)
            }
        }
    }

    private func friendlyConnectionError(_ error: Error) -> String {
        if let monitorError = error as? MonitorError, case .codexNotFound = monitorError {
            return monitorError.localizedDescription
        }
        return "暂时无法连接 Codex 用量服务，应用会自动重试。"
    }

    func refreshTasks(force: Bool = true) {
        guard !stopped, !visiblePanels.isEmpty else { return }
        if taskPollInFlight {
            if force { manualTaskPending = true }
            return
        }
        taskPollInFlight = true
        let generation = detailGeneration
        if force { isRefreshingTasks = true }
        refreshAPIUsage()
        taskWorker.async { [weak self] in
            guard let self else { return }
            let tasks = Result { try self.taskDatabase.read(self.taskDatabaseURL().path, force: force) }
            DispatchQueue.main.async {
                self.taskPollInFlight = false
                if self.isRefreshingTasks { self.isRefreshingTasks = false }
                guard !self.stopped, !self.visiblePanels.isEmpty else { return }
                guard self.detailGeneration == generation else {
                    self.refreshTasks()
                    return
                }
                switch tasks {
                case .success(let rows):
                    if let rows {
                        self.rolloutPaths = rows.paths
                    }
                    let previousID = self.selectedContextTask?.id
                    let records = rows.map { ContextTaskSelection.normalized($0.tasks) } ?? self.taskRecords
                    if records != self.taskRecords {
                        self.taskRecords = records
                        self.persistTaskRecords(records)
                    }
                    self.contextSelection.reconcile(with: self.taskRecords)
                    if previousID != self.selectedContextTask?.id {
                        self.contextSnapshot = nil
                        self.contextReadAt = nil
                        _ = self.contextSelection.beginRead() // Invalidate any previous task's in-flight result.
                    }
                    if rows != nil || force { self.tasksReadAt = Date() }
                    if self.taskReadError != nil { self.taskReadError = nil }
                case .failure:
                    self.taskReadError = "读取失败，保留上次任务数据"
                }
                self.refreshContext(force: force)
                if self.manualTaskPending {
                    self.manualTaskPending = false
                    self.refreshTasks()
                }
            }
        }
    }

    func selectContextTask(_ id: String?) {
        contextSelection.select(id)
        contextSnapshot = nil
        contextReadAt = nil
        refreshContext()
    }

    func setSubscriptionRenewalDate(_ date: Date?) {
        subscriptionAnchor = date.flatMap { CalendarDate(date: $0) }
        SubscriptionPreferences(defaults: defaults).saveAnchor(subscriptionAnchor)
    }

    func refreshContext(force: Bool = true) {
        guard !stopped, !visiblePanels.isEmpty else { return }
        guard let task = selectedContextTask else {
            contextSnapshot = nil
            return
        }
        let stamp = rolloutPaths[task.id].flatMap(FileStamp.init)
        if !force, let stamp, stamp == lastContextStamp, contextSnapshot?.threadId == task.id { return }
        // Coalesce rapid switches into one follow-up read, never a queue of old selections.
        guard !isRefreshingContext else { contextReadPending = true; return }
        isRefreshingContext = true
        contextReadPending = false
        let request = contextSelection.beginRead()
        contextWorker.async { [weak self] in
            guard let self else { return }
            let value = self.readContext(threadID: task.id)
            DispatchQueue.main.async {
                self.isRefreshingContext = false
                guard !self.stopped else { return }
                if self.contextSelection.accepts(request, threadID: task.id, records: self.taskRecords) {
                    self.lastContextStamp = ["read_failed", "database_unavailable", "rollout_unavailable"].contains(value?.error ?? "") ? nil : stamp
                    self.contextSnapshot = value
                    self.contextReadAt = Date()
                }
                if self.contextReadPending { self.refreshContext() }
            }
        }
    }

    private func readContext(threadID: String) -> ContextSnapshot? {
        let unavailable = ContextSnapshot(threadId: threadID, source: "unavailable", error: "read_failed")
        guard let script = Bundle.main.url(forResource: "context_snapshot", withExtension: "py") else { return unavailable }
        do {
            let data = try Self.runLocalProcess(executable: "/usr/bin/python3", arguments: [script.path, "--thread-id", threadID])
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let value = try decoder.decode(ContextSnapshot.self, from: data)
            return value.threadId == threadID ? value : unavailable
        } catch { return unavailable }
    }

    private static func hasPreviousAPIRecords(in directory: URL) -> Bool {
        let database = directory.appendingPathComponent("usage.sqlite3")
        guard FileManager.default.fileExists(atPath: database.path) else { return false }
        let result = try? runLocalProcess(executable: "/usr/bin/sqlite3", arguments: [
            "-readonly", database.path, "SELECT 1 FROM api_usage LIMIT 1;"
        ])
        return result == Data("1\n".utf8)
    }

    private static func runLocalProcess(executable: String, arguments: [String]) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Local reads are independent from network collection; cap unexpected hangs.
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        guard process.terminationStatus == 0 else { throw MonitorError.invalidResponse }
        return data
    }

    private func readAPIActivity(provider: String? = nil) throws -> [String: APIActivity] {
        let database = dataDirectory.appendingPathComponent("usage.sqlite3")
        guard FileManager.default.fileExists(atPath: database.path) else { return [:] }
        // Built-in and custom providers use APIChannel's restricted ID alphabet.
        if let provider, !APIChannel.validID(provider) { throw MonitorError.invalidResponse }
        let filter = provider.map { "WHERE LOWER(provider) = '\($0)'" } ?? ""
        let query = """
        SELECT LOWER(provider) AS provider, COUNT(*) AS count, SUM(total_tokens) AS total, MAX(captured_at) AS last
        FROM api_usage \(filter) GROUP BY LOWER(provider);
        """
        let data = try Self.runLocalProcess(executable: "/usr/bin/sqlite3", arguments: ["-readonly", "-json", database.path, query])
        guard !data.isEmpty else { return [:] }
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw MonitorError.invalidResponse }
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard let provider = row.string("provider"), let count = row.integer("count"), let total = row.integer("total"), let last = row.integer("last") else { return nil }
            return (provider, APIActivity(count: count, totalTokens: total, lastReceivedAt: Date(timeIntervalSince1970: TimeInterval(last))))
        })
    }

    private func startAPIUsageServer() {
        guard apiServerProcess == nil else { return }
        if isAPIUsageServerHealthy() {
            DispatchQueue.main.async { self.apiMonitorAvailable = self.apiReceiverEnabled }
            return
        }
        guard let resources = Bundle.main.resourceURL else { return }
        let serverScript = resources.appendingPathComponent("api_usage_server.py")
        guard FileManager.default.fileExists(atPath: serverScript.path) else { return }

        let pythonCandidates = [
            "/usr/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3"
        ]
        guard let python = pythonCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            DispatchQueue.main.async { self.apiMonitorAvailable = false }
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [serverScript.path, "--port", String(apiPort)]
        process.currentDirectoryURL = resources
        var environment = ProcessInfo.processInfo.environment
        environment["TOKEN_USAGE_MONITOR_HOME"] = dataDirectory.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        if let log = try? FileHandle(forWritingTo: dataDirectory.appendingPathComponent("api-monitor.log")) {
            _ = try? log.seekToEnd()
            process.standardError = log
        } else {
            process.standardError = FileHandle.nullDevice
        }
        do {
            try process.run()
            apiServerProcess = process
            process.terminationHandler = { [weak self, weak process] _ in
                guard let self, let process else { return }
                self.receiverWorker.async {
                    guard self.apiServerProcess === process else { return }
                    self.apiServerProcess = nil
                    let isAvailable = self.isAPIUsageServerHealthy()
                    DispatchQueue.main.async { self.apiMonitorAvailable = self.apiReceiverEnabled && isAvailable }
                }
            }
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline, process.isRunning, !isAPIUsageServerHealthy() {
                Thread.sleep(forTimeInterval: 0.1)
            }
            let isAvailable = isAPIUsageServerHealthy()
            if !isAvailable, process.isRunning { process.terminate() }
            DispatchQueue.main.async { self.apiMonitorAvailable = self.apiReceiverEnabled && isAvailable }
        } catch {
            DispatchQueue.main.async { self.apiMonitorAvailable = false }
        }
    }

    private func isAPIUsageServerHealthy() -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(apiPort)/health") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 0.75
        let semaphore = DispatchSemaphore(value: 0)
        var isHealthy = false
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data,
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            isHealthy = payload["ok"] as? Bool == true
                && payload["service"] as? String == "token-usage-monitor"
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 1) == .timedOut { task.cancel() }
        return isHealthy
    }

    private func readAPIUsageRecords() throws -> [APIUsageRecord] {
        let database = dataDirectory.appendingPathComponent("usage.sqlite3")
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        let query = """
        SELECT id, captured_at AS capturedAt, provider, model, task_name AS taskName,
               input_tokens AS inputTokens, cached_input_tokens AS cachedInputTokens,
               output_tokens AS outputTokens, reasoning_tokens AS reasoningTokens,
               total_tokens AS totalTokens, source
        FROM api_usage ORDER BY captured_at DESC, id DESC LIMIT 8;
        """
        let data = try Self.runLocalProcess(executable: "/usr/bin/sqlite3", arguments: ["-readonly", "-json", database.path, query])
        guard !data.isEmpty else { return [] }
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw MonitorError.invalidResponse }
        return rows.compactMap { row in
            guard let id = row.integer("id"), let capturedAt = row.integer("capturedAt"),
                  let provider = row.string("provider"), let model = row.string("model"),
                  let total = row.integer("totalTokens") else { return nil }
            return APIUsageRecord(id: id, capturedAt: Date(timeIntervalSince1970: TimeInterval(capturedAt)),
                provider: provider, model: model, taskName: row.string("taskName"),
                inputTokens: row.integer("inputTokens") ?? 0, cachedInputTokens: row.integer("cachedInputTokens") ?? 0,
                outputTokens: row.integer("outputTokens") ?? 0, reasoningTokens: row.integer("reasoningTokens") ?? 0,
                totalTokens: total, source: row.string("source") ?? "response")
        }
    }

    private func taskDatabaseURL() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let homePath = environment["CODEX_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        let codexDirectory = URL(fileURLWithPath: (homePath as NSString).expandingTildeInPath)
        let databaseURL: URL
        if let override = environment["CODEX_STATE_DB"], !override.isEmpty {
            databaseURL = URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        } else {
        let candidates = try FileManager.default.contentsOfDirectory(at: codexDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("state_") && $0.pathExtension == "sqlite" && Int($0.deletingPathExtension().lastPathComponent.dropFirst(6)) != nil }
        func version(_ url: URL) -> Int { Int(url.deletingPathExtension().lastPathComponent.dropFirst(6)) ?? -1 }
        guard let newest = candidates.max(by: { version($0) < version($1) }) else {
            throw MonitorError.server("未找到 Codex 本地任务数据库")
        }
        databaseURL = newest
        }

        return databaseURL
    }

    private func persistTaskRecords(_ records: [TaskUsageRecord]) {
        guard let data = try? JSONEncoder().encode(TaskRecordsCache(records: records)) else { return }
        try? data.write(to: taskRecordsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: taskRecordsURL.path)
    }

    private func persist(_ value: UsageSnapshot) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: snapshotURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
    }

    private func evaluateAlerts(previous: UsageSnapshot, current: UsageSnapshot) {
        guard notificationsEnabled else { return }
        let now = Date()
        for window in current.rateWindows {
            let old = previous.rateWindows.first(where: { $0.id == window.id })
            for threshold in thresholds where window.remainingPercent <= Double(threshold) {
                if old == nil || (old?.remainingPercent ?? 100) > Double(threshold) {
                    sendNotification(
                        title: "Codex 余量提醒",
                        body: "\(window.displayName)剩余 \(Int(window.remainingPercent.rounded()))%"
                    )
                }
            }
            if let old, let oldReset = old.resetsAt, let newReset = window.resetsAt,
               newReset > oldReset, window.usedPercent < old.usedPercent {
                sendNotification(title: "Codex 额度已刷新", body: "\(window.displayName)的新额度已经到账")
            }
            if let reset = window.resetsAt {
                let remaining = reset.timeIntervalSince(now)
                let warning = TimeInterval(resetWarningMinutes * 60)
                let notificationKey = Keys.notifiedResetPrefix + window.id + "." + String(Int(reset.timeIntervalSince1970))
                if remaining > 0, remaining <= warning, !defaults.bool(forKey: notificationKey) {
                    let minutes = max(1, Int(ceil(remaining / 60)))
                    sendNotification(title: "Codex 即将刷新", body: "\(window.displayName)将在约 \(minutes) 分钟后刷新")
                    defaults.set(true, forKey: notificationKey)
                }
            }
        }
        if current.availableResetCreditCount() > previous.availableResetCreditCount() {
            let count = current.availableResetCreditCount() - previous.availableResetCreditCount()
            sendNotification(title: "Codex 额外刷新可用", body: "检测到 \(count) 个新的重置机会；到期自动使用取决于独立后台策略")
        }
    }

    private func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        ))
    }
}

private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

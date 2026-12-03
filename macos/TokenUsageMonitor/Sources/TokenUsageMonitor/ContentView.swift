import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct MonitorPanel: View {
    let panel: MonitorStore.DetailPanel
    @ObservedObject var monitor: MonitorStore
    @ObservedObject var presentationController: AppPresentationController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsSettings = false
    @State private var showsSupplementalLimits = false
    @State private var showsAPIDetails = false
    @State private var showsUsageDetails = false
    @State private var hoveredDate: String?
    @State private var taskSearch = ""
    @State private var showsTaskPicker = false
    @State private var pickerHistory: [TaskUsageRecord] = []
    @State private var reloadPickerOnRead = false
    @State private var pickerGeneration = 0
    @State private var activeLimit = 5
    @State private var searchLimit = 10
    @State private var archiveLimit = 10
    @State private var showsArchived = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                if showsSettings { settings }
                else if showsTaskPicker { taskUsageCard }
                else { dashboard }
            }
            .id(showsTaskPicker)
            Divider()
            footer
        }
        .frame(minWidth: 390, idealWidth: 420, minHeight: 540, idealHeight: 640)
        .background(GlassBackground())
        .buttonStyle(GlassButtonStyle())
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let logo = appLogo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 40, height: 40)
            } else {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 40, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Token监测").font(.headline)
                HStack(spacing: 5) {
                    Circle()
                        .fill(monitor.quotaIsCurrent ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(monitor.connectionState.isConnected && !monitor.quotaIsCurrent ? "账号额度待更新" : monitor.connectionState.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button { presentationController.toggleQuotaBadge(monitor: monitor) } label: {
                Image(systemName: presentationController.isQuotaBadgePinned ? "pin.fill" : "pin")
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(GlassButtonStyle(compact: true))
            .foregroundStyle(presentationController.isQuotaBadgePinned ? Color.accentColor : Color.primary)
            .help(presentationController.isQuotaBadgePinned ? "隐藏顶部余量浮标" : "固定余量数字到屏幕顶部")
            Button { showsTaskPicker = false; showsSettings.toggle() } label: {
                Image(systemName: showsSettings ? "xmark" : "gearshape")
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(GlassButtonStyle(compact: true))
            .help(showsSettings ? "返回" : "设置")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let update = monitor.availableUpdate {
                Button { monitor.openAvailableUpdate() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("发现新版本 \(update.version)")
                        Spacer()
                        Text("查看更新")
                    }
                    .font(.caption.weight(.medium))
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(GlassButtonStyle(compact: true))
                .foregroundStyle(.blue)
            }

            if let primary = monitor.primaryWindow {
                rateCard(primary)
            } else if monitor.connectionState == .starting {
                HStack { ProgressView().controlSize(.small); Text("首次读取账号额度…") }
                    .font(.subheadline).padding(12)
            }
            if let error = monitor.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }

            ContextUsageCard(monitor: monitor, switchTask: openTaskPicker)
            if !monitor.snapshot.rateWindows.isEmpty {
                ForEach(visibleRateWindows.filter { $0.id != monitor.primaryWindow?.id }) { window in rateCard(window) }
                if hiddenSupplementalCount > 0 && !showsSupplementalLimits {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsSupplementalLimits = true }
                    } label: {
                        Label("显示 \(hiddenSupplementalCount) 个未使用的模型专属额度", systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(GlassButtonStyle(compact: true))
                    .foregroundStyle(.secondary)
                } else if showsSupplementalLimits && supplementalWindows.count > 0 {
                    Button("隐藏未使用的模型专属额度") {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsSupplementalLimits = false }
                    }
                    .buttonStyle(GlassButtonStyle(compact: true))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            apiUsageCard
            DisclosureGroup("用量详情", isExpanded: $showsUsageDetails) {
                if showsUsageDetails {
                    if let account = monitor.snapshot.account { summaryCard(account) }
                    historyChart
                }
            }
            .onAppear { monitor.setUsageDetails(panel, expanded: showsUsageDetails) }
            .onChange(of: showsUsageDetails) { expanded in
                hoveredDate = nil
                monitor.setUsageDetails(panel, expanded: expanded)
            }
            .onDisappear { monitor.setUsageDetails(panel, expanded: false) }
            .padding(12).glassCard()

            if monitor.snapshot.availableResetCreditCount() > 0 {
                Label("可用额外刷新：\(monitor.snapshot.availableResetCreditCount())", systemImage: "sparkles")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.mint)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .padding(14)
    }

    private func rateCard(_ window: RateWindow) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(window.displayName).font(.subheadline.weight(.semibold))
                    if !monitor.quotaIsCurrent { Text("历史记录").font(.caption2).foregroundStyle(.orange) }
                    if window.limitID != "codex" {
                        Text("模型专属").font(.caption2).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                    } else if window.windowName == "secondary" {
                        Text("次级").font(.caption2).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                }
                Spacer()
                RemainingRing(
                    remainingPercent: monitor.quotaIsCurrent ? window.remainingPercent : nil,
                    size: 58,
                    lineWidth: 5,
                    fontSize: 13
                )
            }
            ProgressView(value: window.remainingPercent, total: 100)
                .tint(monitor.quotaIsCurrent ? remainingColor(window.remainingPercent) : .gray)
            HStack {
                Text("\(monitor.quotaIsCurrent ? "已使用" : "上次已使用") \(Int(window.usedPercent.rounded()))%")
                Spacer()
                if let reset = window.resetsAt {
                    if reset > Date() { Text("刷新 ") + Text(reset, style: .relative) }
                    else { Text("重置时间已过，等待更新").foregroundStyle(.orange) }
                } else {
                    Text("刷新时间未知")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if window.limitID != "codex" {
                Text("独立可用额度，不代表当前正在使用此模型")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .glassCard()
    }

    private func summaryCard(_ account: AccountSummary) -> some View {
        HStack(spacing: 0) {
            metric(title: "累计 Token", value: compact(account.lifetimeTokens))
            Divider().frame(height: 38)
            metric(title: "单日峰值", value: compact(account.peakDailyTokens))
            Divider().frame(height: 38)
            metric(title: "连续使用", value: account.currentStreakDays.map { "\($0) 天" } ?? "—")
        }
        .padding(.vertical, 10)
        .glassCard()
    }

    private func metric(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.subheadline.monospacedDigit().weight(.semibold))
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var historyChart: some View {
        let days = TrendDay.fortnight(monitor.snapshot.dailyUsage)
        let reported = days.compactMap(\.tokens)
        let total = reported.reduce(Decimal.zero) { $0 + Decimal($1) }
        let maximum = Double(reported.max() ?? 1)
        let axisDates = [0, 4, 9, 13].compactMap { days.indices.contains($0) ? days[$0].date : nil }
        let hovered = days.first { $0.date == hoveredDate }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("近 14 个自然日").font(.subheadline.weight(.semibold))
                Spacer()
                if let hovered {
                    Text("\(chartDateLabel(hovered.date)) · \(hovered.tokens.map { "\($0.formatted()) tokens" } ?? "未上报")")
                        .font(.caption2.monospacedDigit())
                } else if !reported.isEmpty {
                    Text("已上报合计 \(total.formatted())").font(.caption.monospacedDigit())
                }
            }
            Text("已上报 \(reported.count)/14 天 · 空缺为未上报").font(.caption2).foregroundStyle(.secondary)
            Chart(days) { day in
                if let tokens = day.tokens {
                    BarMark(x: .value("日期", day.date), y: .value("Token", Double(tokens)))
                        .foregroundStyle(hovered == nil || hovered?.id == day.id ? Color.accentColor : Color.accentColor.opacity(0.4))
                        .cornerRadius(2)
                        .accessibilityLabel(chartDateLabel(day.date))
                        .accessibilityValue("\(tokens.formatted()) tokens")
                }
                if hovered?.id == day.id {
                    RuleMark(x: .value("日期", day.date)).foregroundStyle(Color.secondary.opacity(0.4))
                }
            }
            .chartXScale(domain: days.map(\.date))
            .chartXAxis {
                AxisMarks(values: axisDates) { value in
                    AxisValueLabel {
                        if let date = value.as(String.self) { Text(chartDateLabel(date)) }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.15))
                    AxisValueLabel {
                        if let number = value.as(Int.self) { Text(compact(number)) }
                    }
                }
            }
            .chartYScale(domain: 0...max(1, maximum * 1.12))
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let plotFrame = geometry[proxy.plotAreaFrame]
                                guard plotFrame.contains(location) else {
                                    hoveredDate = nil
                                    return
                                }
                                let x = location.x - plotFrame.origin.x
                                guard let date: String = proxy.value(atX: x) else {
                                    hoveredDate = nil
                                    return
                                }
                                hoveredDate = date
                            case .ended:
                                hoveredDate = nil
                            }
                        }
                }
            }
            .frame(height: 125)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredDate)
        }
        .padding(12)
        .glassCard()
    }

    private func openTaskPicker() {
        // Pin the candidate rows until an explicit refresh or a new visit. A
        // changing automatically followed task must not move the row under the pointer.
        pickerGeneration = monitor.detailGeneration
        pickerHistory = monitor.contextHistory
        reloadPickerOnRead = monitor.tasksReadAt == nil || pickerHistory.isEmpty
        taskSearch = ""
        activeLimit = 5
        searchLimit = 10
        archiveLimit = 10
        showsArchived = false
        showsTaskPicker = true
    }

    private var taskUsageCard: some View {
        let list = TaskPickerResults(history: pickerHistory, search: taskSearch)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { showsTaskPicker = false } label: { Label("返回", systemImage: "chevron.left") }
                Text("切换任务").font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    reloadPickerOnRead = true
                    monitor.refreshTasks()
                } label: {
                    HStack(spacing: 4) {
                        if monitor.isRefreshingTasks { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text("刷新")
                    }.font(.caption)
                }
                .disabled(monitor.isRefreshingTasks)
                .help("立即重新读取任务、上下文和本地 API 记录")
            }
            Group {
                if let error = monitor.taskReadError {
                    Text(error).font(.caption2).foregroundStyle(.orange)
                } else if let time = monitor.tasksReadAt {
                    HStack(spacing: 3) {
                        Text("最近读取 · " + time.formatted(date: .omitted, time: .standard))
                        Spacer()
                        Text("每 5 秒尝试更新")
                    }.font(.caption2).foregroundStyle(.secondary)
                } else { Text("等待首次读取").font(.caption2).foregroundStyle(.secondary) }
            }
            Text("Codex 本地任务累计计数；重复输入可能累计计入，子代理是否合入尚未核实。")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("搜索其他任务名称或编号", text: $taskSearch).textFieldStyle(.roundedBorder)
                .onChange(of: taskSearch) { _ in searchLimit = 10 }
            Text("搜索最近 100 条任务记录，含归档任务").font(.caption2).foregroundStyle(.secondary)
            if list.searching {
                if list.matches.isEmpty { Text("没有匹配的其他任务").font(.caption) }
                taskRows(list.matches.prefix(searchLimit))
                if list.matches.count > searchLimit { Button("显示更多结果") { searchLimit += 10 } }
            } else {
                Text("最近未归档任务").font(.caption.weight(.semibold))
                if list.active.isEmpty { Text("暂无其他未归档任务").font(.caption) }
                taskRows(list.active.prefix(activeLimit))
                if list.active.count > activeLimit { Button("更多未归档任务") { activeLimit += 10 } }
                if !list.archived.isEmpty {
                    DisclosureGroup("已归档（\(list.archived.count)）", isExpanded: $showsArchived) {
                        if showsArchived {
                            taskRows(list.archived.prefix(archiveLimit))
                            if list.archived.count > archiveLimit { Button("更多归档任务") { archiveLimit += 10 } }
                        }
                    }
                }
            }
        }
        .padding(14)
        .onChange(of: monitor.tasksReadAt) { _ in
            if reloadPickerOnRead || pickerGeneration != monitor.detailGeneration {
                pickerGeneration = monitor.detailGeneration
                pickerHistory = monitor.contextHistory
                reloadPickerOnRead = false
            }
        }
    }

    private func taskRows(_ visible: ArraySlice<TaskUsageRecord>) -> some View {
        ForEach(visible) { task in
            let available = monitor.taskRecords.contains { $0.id == task.id }
            Button {
                guard available else { return }
                monitor.selectContextTask(task.id)
                showsTaskPicker = false
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.displayTitle)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Text(String(task.id.suffix(8)))
                            if task.archived { Text("已归档") }
                            Text(task.updatedAt, style: .relative)
                            if let model = task.model, !model.isEmpty {
                                Text("·")
                                Text(model)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(compact(task.tokens))
                        .font(.caption.monospacedDigit().weight(.semibold))
                    Text("tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!available)
            .buttonStyle(GlassButtonStyle(compact: true)).padding(.vertical, 3)
            .help("\(task.displayTitle)\n累计 \(task.tokens.formatted()) tokens\n任务更新时间：\(task.updatedAt.formatted())")
            if task.id != visible.last?.id { Divider() }
        }
    }

    private var apiUsageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            DisclosureGroup(isExpanded: $showsAPIDetails) {
                if showsAPIDetails {
                    apiDetails
                        .onAppear { monitor.setAPIDetails(panel, expanded: true) }
                        .onDisappear { monitor.setAPIDetails(panel, expanded: false) }
                }
            } label: {
                HStack {
                    Text("API 明细").font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(monitor.apiReceiverEnabled ? (monitor.apiMonitorAvailable ? "接收中" : "接收端未就绪") : "本机接收未启用")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if !showsAPIDetails, let provider = monitor.menuAPIProvider {
                let quota = monitor.apiQuota(for: provider)
                Text("\(quota.displayName) · \(monitor.apiActivity[provider] == nil ? "暂无上报" : "已记录 " + compact(quota.usedTokens) + " tokens")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12).glassCard()
    }

    private var apiDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = monitor.apiReadError {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            if monitor.apiReadAt == nil {
                if monitor.apiReadError == nil { Text("正在读取本地明细…").font(.caption) }
            } else {
                Text("只统计已上报的调用；更换 API 地址不会自动接入。")
                    .font(.caption2).foregroundStyle(.secondary)
                let quotas = monitor.apiQuotaSummaries
                ForEach(quotas) { quota in
                    apiQuotaRow(quota)
                    if quota.id != quotas.last?.id { Divider() }
                }
                if !quotas.isEmpty { Divider() }
                if monitor.apiRecords.isEmpty {
                    Text("暂无调用记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(monitor.apiRecords) { record in
                        HStack(spacing: 9) {
                            Text(record.provider.uppercased())
                                .font(.system(size: 8, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 3)
                                .background(Color.purple.opacity(0.13), in: Capsule())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.displayTaskName).font(.caption.weight(.medium)).lineLimit(1)
                                Text("\(record.model) · \(record.capturedAt, style: .relative)")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text(compact(record.totalTokens))
                                .font(.caption.monospacedDigit().weight(.semibold))
                            Text("tokens").font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3).usageHover()
                        .help("\(record.displayTaskName)\n\(record.model) · \(record.totalTokens.formatted()) tokens\n来源：\(record.source)")
                        if record.id != monitor.apiRecords.last?.id { Divider() }
                    }
                }
            }
        }
    }

    private func apiQuotaRow(_ quota: APIQuotaSummary) -> some View {
        let activity = monitor.apiActivity[quota.provider]
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(quota.displayName).font(.caption.weight(.semibold))
                    if activity != nil { Text("已记录 \(compact(quota.usedTokens)) tokens")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                }
                Spacer()
                if activity != nil, let remainingPercent = quota.remainingPercent {
                    RemainingRing(
                        remainingPercent: remainingPercent,
                        size: 42,
                        lineWidth: 4,
                        fontSize: 10
                    )
                }
            }
            if let activity {
                HStack {
                    Text("已收到 \(activity.count) 条记录")
                    Spacer()
                    Text("最近记录 ") + Text(activity.lastReceivedAt, style: .relative)
                }.font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("等待首次上报 · 尚不能判断实际消耗").font(.caption2).foregroundStyle(.orange)
            }
            if activity != nil, let remaining = quota.remainingTokens,
               let budget = quota.budgetTokens,
               let remainingPercent = quota.remainingPercent {
                ProgressView(value: remainingPercent, total: 100)
                    .tint(remainingColor(remainingPercent))
                HStack {
                    Text("剩余 \(compact(remaining))")
                    Spacer()
                    Text("本地预算 \(compact(budget)) tokens")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            } else if quota.budgetTokens == nil {
                Text("可在设置中填写本地 Token 预算")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            SubscriptionSettings(monitor: monitor)
            Divider()
            Group {
                Text("提醒设置").font(.headline)
                Toggle("系统通知", isOn: $monitor.notificationsEnabled)
                    .onChange(of: monitor.notificationsEnabled) { _ in monitor.updateNotificationPermissionIfNeeded() }
                VStack(alignment: .leading, spacing: 5) {
                    Text("低余量提醒").font(.subheadline)
                    TextField("20, 5, 0", text: $monitor.thresholdText).textFieldStyle(.roundedBorder)
                    Text("剩余比例降到这些数值时提醒，以逗号分隔").font(.caption).foregroundStyle(.secondary)
                }
                Stepper("刷新前提醒：\(monitor.resetWarningMinutes) 分钟", value: $monitor.resetWarningMinutes, in: 5...240, step: 5)
            }

            Group {
                Divider()
                Text("应用").font(.headline)
                LaunchAtLoginToggle()
                Toggle("自动检查更新", isOn: $monitor.automaticallyChecksForUpdates)
                HStack {
                    Button("检查更新") { monitor.checkForUpdates() }
                        .disabled(monitor.isCheckingForUpdates)
                    if monitor.isCheckingForUpdates { ProgressView().controlSize(.small) }
                    Spacer()
                    Text(monitor.updateStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button("打开本地数据目录") { monitor.openDataFolder() }
            }

            Group {
                Divider()
                Text("API 监控").font(.headline)
                Toggle("启用本机 API 接收端", isOn: Binding(
                    get: { monitor.apiReceiverEnabled }, set: { monitor.setAPIReceiverEnabled($0) }
                ))
                Picker("菜单栏圆环显示", selection: $monitor.menuQuotaSource) {
                    ForEach(MenuQuotaSource.allCases) { source in
                        Text(source.label).tag(source)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("本地 API Token 预算").font(.subheadline)
                    TextField("OpenAI，例如 1000000", text: $monitor.openAIBudgetText)
                        .textFieldStyle(.roundedBorder)
                    TextField("DeepSeek，例如 1000000", text: $monitor.deepSeekBudgetText)
                        .textFieldStyle(.roundedBorder)
                    Text("仅接受正整数；留空或无效时不显示余量。剩余预算 = 本地预算 − 已记录用量，不代表账户余额。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                APIChannelSettings(monitor: monitor)
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本机记录端点").font(.subheadline)
                        Text("http://127.0.0.1:47821/v1/usage")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("http://127.0.0.1:47821/v1/usage", forType: .string)
                    }
                }
                Text("将 OpenAI、DeepSeek 或兼容 API 响应中的 usage 对象发送到此端点，即可按模型和任务记录。API Key 不应发送给监控器。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Group {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label("只提取本地用量元数据，不保存对话正文", systemImage: "lock.shield")
                    Label("额外刷新只提醒，不会自动兑换", systemImage: "hand.raised")
                    Label("打开面板时每 5 秒刷新任务，收起后暂停；账户额度每 30 秒尝试刷新", systemImage: "clock.arrow.circlepath")
                    Label("本机保存任务名称与 Token 数，不保存对话正文", systemImage: "text.badge.checkmark")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
        HStack {
            if monitor.snapshot.capturedAt > .distantPast {
                Text("额度更新于 ") + Text(monitor.snapshot.capturedAt, style: .relative)
            } else {
                Text("尚无账号额度记录")
            }
            Spacer()
            Button { monitor.refresh() } label: {
                if monitor.isRefreshing { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(GlassButtonStyle(compact: true))
            .disabled(monitor.isRefreshing)
            .help("刷新账户额度与本地记录")
            Button { NSApplication.shared.terminate(nil) } label: {
                Label("退出", systemImage: "power")
            }
            .buttonStyle(GlassButtonStyle(compact: true))
            .accessibilityLabel("退出 Token监测")
            .help("退出 Token监测并停止本应用的后台采集")
        }
        TimelineView(.periodic(from: .now, by: 60)) { tick in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "calendar")
                if let anchor = monitor.subscriptionAnchor, let date = MonthlyRenewal.next(anchor: anchor, now: tick.date) {
                    Text("预计续费 \(date.formatted(date: .abbreviated, time: .omitted)) · \(SubscriptionRenewal.status(for: date, now: tick.date))")
                } else { Text("月订阅：未设置预计续费日期") }
                Spacer(minLength: 0)
                Button("设置") { showsSettings = true }.buttonStyle(GlassButtonStyle(compact: true))
            }.font(.caption2)
        }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func remainingColor(_ value: Double) -> Color {
        if value <= 5 { return .red }
        if value <= 20 { return .orange }
        return .accentColor
    }

    private var appLogo: NSImage? {
        guard let url = Bundle.main.url(forResource: "AppLogo", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }

    private func compact(_ number: Int?) -> String {
        guard let number else { return "—" }
        return number.formatted(.number.notation(.compactName))
    }

    private func chartDateLabel(_ value: String) -> String {
        let components = value.split(separator: "-")
        guard components.count == 3,
              let month = Int(components[1]),
              let day = Int(components[2]) else { return value }
        return "\(month)/\(day)"
    }

    private var supplementalWindows: [RateWindow] {
        monitor.snapshot.rateWindows.filter { $0.limitID != "codex" }
    }

    private var hiddenSupplementalCount: Int {
        supplementalWindows.filter { $0.usedPercent == 0 }.count
    }

    private var visibleRateWindows: [RateWindow] {
        monitor.snapshot.rateWindows.filter {
            $0.limitID == "codex" || $0.usedPercent > 0 || showsSupplementalLimits
        }
    }
}

private struct LaunchAtLoginToggle: View {
    @State private var enabled = SMAppService.mainApp.status == .enabled
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("登录时自动启动", isOn: Binding(get: { enabled }, set: { update($0) }))
            if let errorText { Text(errorText).font(.caption).foregroundStyle(.orange) }
        }
    }

    private func update(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            enabled = value
            errorText = nil
        } catch {
            enabled = SMAppService.mainApp.status == .enabled
            errorText = "请将应用移到“应用程序”文件夹后再开启"
        }
    }
}

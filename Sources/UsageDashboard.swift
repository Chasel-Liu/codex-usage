import Charts
import SwiftUI

@MainActor
final class DashboardModel: ObservableObject {
    @Published private(set) var report: LocalUsageReport?
    @Published private(set) var refreshing = false
    @Published private(set) var error: String?

    private let store = LocalUsageStore()

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                report = try await store.refresh()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

enum UsagePeriod: String, CaseIterable, Identifiable {
    case today = "今天", week = "7 天", month = "30 天", quarter = "90 天", all = "全部"

    var id: Self { self }

    var days: Int? {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .quarter: return 90
        case .all: return nil
        }
    }
}

struct UsageGroup: Identifiable {
    let id: String
    let label: String
    let detail: String?
    var tokens = TokenTotals()
    var sessions = Set<String>()

    mutating func append(_ item: LocalUsageEntry) {
        tokens.add(item.tokens)
        sessions.insert(item.session)
    }
}

struct UsageDay: Identifiable {
    var id: Date { date }
    let date: Date
    var tokens = TokenTotals()
}

struct UsageBreakdown {
    private static let unknownModel = "未记录模型"

    var tokens = TokenTotals()
    var periodTotal = 0
    var sessions = Set<String>()
    var projects: [UsageGroup] = []
    var models: [UsageGroup] = []
    var sessionsByUsage: [UsageGroup] = []
    var trend: [UsageDay] = []
    var monthly = false

    static func modelLabel(_ item: LocalUsageEntry) -> String {
        item.model ?? unknownModel
    }

    static func sessionLabel(_ id: String, names: [String: String]) -> String {
        names[id] ?? "会话 \(id.prefix(8))"
    }

    init(entries: [LocalUsageEntry], period: UsagePeriod, project: String?,
         model: String?, session: String? = nil, sessionNames: [String: String] = [:],
         now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        let today = calendar.startOfDay(for: now)
        let firstDate = period.days.flatMap { calendar.date(byAdding: .day, value: 1 - $0, to: today) }
        let nextDay = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        let datedEntries = entries.filter { item in
            firstDate.map { item.date >= $0 && item.date < nextDay } ?? true
        }
        periodTotal = datedEntries.reduce(0) { $0 + $1.tokens.total }
        let window = datedEntries.filter { item in
            (project.map { item.project.id == $0 } ?? true)
                && (model.map { Self.modelLabel(item) == $0 } ?? true)
                && (session.map { item.session == $0 } ?? true)
        }
        var projects: [String: UsageGroup] = [:]
        var models: [String: UsageGroup] = [:]
        var sessionGroups: [String: UsageGroup] = [:]
        var trend: [Date: TokenTotals] = [:]
        let oldest = window.map(\.date).min() ?? today
        monthly = firstDate == nil && (calendar.dateComponents([.day], from: oldest, to: now).day ?? 0) > 90
        let unit: Calendar.Component = monthly ? .month : .day

        for item in window {
            tokens.add(item.tokens)
            sessions.insert(item.session)
            let project = item.project
            projects[project.id, default: UsageGroup(id: project.id, label: project.name, detail: project.path)]
                .append(item)
            let model = Self.modelLabel(item)
            models[model, default: UsageGroup(id: model, label: model, detail: nil)].append(item)
            let session = item.session
            sessionGroups[session, default: UsageGroup(id: session,
                label: Self.sessionLabel(session, names: sessionNames),
                detail: sessionNames[session].map { _ in String(session.prefix(8)) })].append(item)
            let sampleDate = calendar.dateInterval(of: unit, for: item.date)?.start ?? calendar.startOfDay(for: item.date)
            trend[sampleDate, default: TokenTotals()].add(item.tokens)
        }

        if !window.isEmpty {
            var cursor = calendar.dateInterval(of: unit, for: firstDate ?? oldest)?.start ?? today
            while cursor <= today {
                if trend[cursor] == nil { trend[cursor] = TokenTotals() }
                guard let next = calendar.date(byAdding: unit, value: 1, to: cursor), next > cursor else { break }
                cursor = next
            }
        }

        self.projects = projects.values.sorted(by: Self.sortGroups)
        self.models = models.values.sorted(by: Self.sortGroups)
        sessionsByUsage = sessionGroups.values.sorted(by: Self.sortGroups)
        self.trend = trend.sorted { $0.key < $1.key }.map { UsageDay(date: $0.key, tokens: $0.value) }
    }

    func shareOfPeriod(_ amount: Int) -> Double {
        periodTotal == 0 ? 0 : Double(amount) / Double(periodTotal)
    }

    private static func sortGroups(_ left: UsageGroup, _ right: UsageGroup) -> Bool {
        if left.tokens.total != right.tokens.total { return left.tokens.total > right.tokens.total }
        if left.label != right.label { return left.label.localizedStandardCompare(right.label) == .orderedAscending }
        return left.id < right.id
    }
}

struct UsageDashboard: View {
    @ObservedObject var model: DashboardModel
    @State private var period: UsagePeriod = .week
    @State private var project: String?
    @State private var selectedModel: String?
    @State private var selectedSession: String?
    @State private var dimension: Dimension = .project
    @State private var selectedDay: Date?

    private enum Dimension: String, CaseIterable {
        case project = "项目", model = "模型", session = "会话"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let report = model.report {
                if report.entries.isEmpty {
                    ContentUnavailableView("还没有本机用量记录", systemImage: "chart.bar",
                                           description: Text("发起一次 Codex 会话后，可在这里刷新统计。"))
                } else {
                    filters(report.entries)
                    if let selectedSession {
                        HStack {
                            Button {
                                self.selectedSession = nil
                            } label: {
                                Label(UsageBreakdown.sessionLabel(selectedSession, names: report.sessionNames),
                                      systemImage: "xmark.circle.fill")
                                    .lineLimit(1)
                            }
                            .help("清除会话筛选")
                            Spacer()
                        }
                        .padding(.horizontal, 26)
                        .padding(.bottom, 10)
                    }
                    Divider()
                    reportContent(report)
                }
            } else if let error = model.error {
                ContentUnavailableView("无法读取统计", systemImage: "exclamationmark.circle",
                                       description: Text(error))
            } else {
                ProgressView("正在读取本机会话…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 570)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, Locale(identifier: "zh_CN"))
        .task {
            model.refresh()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(30))
                    model.refresh()
                } catch {
                    return
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("用量统计")
                    .font(.system(size: 26, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("本机 Codex 会话 · Token")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let report = model.report {
                Text("更新于 \(report.checkedAt, format: .dateTime.hour().minute())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Button(action: model.refresh) {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.refreshing)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 17)
    }

    private func filters(_ entries: [LocalUsageEntry]) -> some View {
        let projects = Set(entries.map(\.project)).sorted {
            if $0.name != $1.name { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.id < $1.id
        }
        let duplicateNames = Set(Dictionary(grouping: projects, by: \.name).filter { $0.value.count > 1 }.keys)
        let models = Set(entries.map(UsageBreakdown.modelLabel)).sorted()
        return HStack(spacing: 12) {
            Picker("时间范围", selection: $period) {
                ForEach(UsagePeriod.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 300)
            .onChange(of: period) { selectedDay = nil }

            Spacer(minLength: 0)
            Picker("项目", selection: $project) {
                Text("所有项目").tag(nil as String?)
                ForEach(projects) { option in
                    let label = duplicateNames.contains(option.name)
                        ? option.path.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? option.name
                        : option.name
                    Text(label).tag(Optional(option.id))
                }
            }
            .labelsHidden()
            .frame(maxWidth: 191)
            .onChange(of: project) { selectedDay = nil }

            Picker("模型", selection: $selectedModel) {
                Text("所有模型").tag(nil as String?)
                ForEach(models, id: \.self) { Text($0).tag(Optional($0)) }
            }
            .labelsHidden()
            .frame(maxWidth: 164)
            .onChange(of: selectedModel) { selectedDay = nil }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 13)
    }

    private func reportContent(_ report: LocalUsageReport) -> some View {
        let data = UsageBreakdown(entries: report.entries, period: period, project: project, model: selectedModel,
                                  session: selectedSession, sessionNames: report.sessionNames)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let error = model.error {
                    Label(error + " 当前显示上次读取的结果。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                } else if report.skippedFiles > 0 {
                    Label("部分会话文件暂时无法读取（\(report.skippedFiles)）", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
                if data.sessions.isEmpty {
                    ContentUnavailableView("当前筛选没有用量", systemImage: "line.3.horizontal.decrease.circle")
                } else {
                    summary(data)
                    HStack(alignment: .top, spacing: 14) {
                        trendCard(data)
                            .frame(maxWidth: .infinity)
                        composition(data.tokens)
                            .frame(width: 249)
                    }
                    breakdown(data)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
        }
    }

    private func summary(_ data: UsageBreakdown) -> some View {
        HStack(spacing: 14) {
            metric("Token 总量", value: data.tokens.total.formatted(), accent: .indigo)
            metric("项目", value: data.projects.count.formatted(), accent: .primary)
            metric("模型", value: data.models.count.formatted(), accent: .primary)
            metric("会话", value: data.sessions.count.formatted(), accent: .primary)
        }
    }

    private func metric(_ title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 22, weight: .semibold).monospacedDigit())
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .usageCard()
        .accessibilityElement(children: .combine)
    }

    private func trendCard(_ data: UsageBreakdown) -> some View {
        let unit: Calendar.Component = data.monthly ? .month : .day
        let calendar = Calendar.autoupdatingCurrent
        let selected = selectedDay.flatMap { date in
            data.trend.first { calendar.isDate($0.date, equalTo: date, toGranularity: unit) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(data.monthly ? "每月 Token" : "每日 Token").font(.headline)
                Spacer()
                if let selected {
                    let label = data.monthly
                        ? selected.date.formatted(.dateTime.year().month())
                        : selected.date.formatted(.dateTime.month().day())
                    Text("\(label) · \(selected.tokens.total.formatted())")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Chart {
                ForEach(data.trend) { day in
                    BarMark(x: .value("日期", day.date, unit: unit), y: .value("Token", day.tokens.total))
                        .foregroundStyle(Color.indigo.opacity(selected == nil || selected?.id == day.id ? 0.85 : 0.32))
                        .cornerRadius(3)
                        .accessibilityLabel(day.date.formatted(date: .abbreviated, time: .omitted))
                        .accessibilityValue(day.tokens.total.formatted())
                }
                if let selected {
                    RuleMark(x: .value("所选日期", selected.date, unit: unit))
                        .foregroundStyle(Color.indigo.opacity(0.25))
                }
            }
            .chartXSelection(value: $selectedDay)
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                    AxisGridLine()
                    if let value = mark.as(Double.self) {
                        AxisValueLabel { Text(value, format: .number.notation(.compactName)) }
                    }
                }
            }
            .frame(height: 145)
        }
        .padding(14)
        .frame(height: 210, alignment: .topLeading)
        .usageCard()
    }

    private func composition(_ tokens: TokenTotals) -> some View {
        let rate = tokens.input > 0 ? Double(tokens.cached) / Double(tokens.input) : nil
        let parts: [(amount: Int, color: Color)] = [
            (tokens.input - tokens.cached, .indigo), (tokens.cached, .teal), (tokens.output, .orange),
        ]
        let compositionTotal = Double(max(1, tokens.input + tokens.output))
        return VStack(alignment: .leading, spacing: 12) {
            Text("Token 构成").font(.headline)
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(parts.indices, id: \.self) { index in
                        Rectangle()
                            .fill(parts[index].color)
                            .frame(width: geometry.size.width * Double(parts[index].amount) / compositionTotal)
                    }
                }
            }
            .frame(height: 7)
            .background(.primary.opacity(0.08))
            .clipShape(Capsule())
            .accessibilityHidden(true)

            tokenRow("未缓存输入", value: tokens.input - tokens.cached, color: .indigo)
            tokenRow("缓存输入", value: tokens.cached, color: .teal)
            tokenRow("输出", value: tokens.output, color: .orange)
            HStack {
                Text("输入缓存占比")
                Spacer()
                Text(rate.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "—")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if tokens.reasoning > 0 {
                LabeledContent("输出中含推理", value: tokens.reasoning.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(height: 210, alignment: .topLeading)
        .usageCard()
    }

    private func tokenRow(_ title: String, value: Int, color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(title)
            Spacer()
            Text(value.formatted()).monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private func breakdown(_ data: UsageBreakdown) -> some View {
        let rows: [UsageGroup]
        switch dimension {
        case .project: rows = data.projects
        case .model: rows = data.models
        case .session: rows = data.sessionsByUsage
        }
        return LazyVStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("用量分布").font(.headline)
                Spacer()
                Picker("分组方式", selection: $dimension) {
                    ForEach(Dimension.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 192)
            }
            .padding(.bottom, 12)

            HStack {
                Text(dimension.rawValue).frame(maxWidth: .infinity, alignment: .leading)
                Text("Token").frame(width: 108, alignment: .trailing)
                Text("占时段总量").frame(width: 82, alignment: .trailing)
                    .help("以所选时间范围内的 Token 总量计算")
                if dimension != .session { Text("会话").frame(width: 56, alignment: .trailing) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.bottom, 7)

            ForEach(rows) { group in
                Divider()
                breakdownRow(group, share: data.shareOfPeriod(group.tokens.total))
            }
        }
        .padding(14)
        .usageCard()
    }

    private func breakdownRow(_ group: UsageGroup, share: Double) -> some View {
        let filter: Binding<String?>
        switch dimension {
        case .project: filter = $project
        case .model: filter = $selectedModel
        case .session: filter = $selectedSession
        }
        let selected = filter.wrappedValue == group.id
        return Button {
            filter.wrappedValue = selected ? nil : group.id
            selectedDay = nil
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(group.label)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        if selected { Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(.indigo) }
                    }
                    if let path = group.detail {
                        Text((path as NSString).abbreviatingWithTildeInPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(group.tokens.total.formatted()).frame(width: 108, alignment: .trailing)
                Text(share, format: .percent.precision(.fractionLength(1))).frame(width: 82, alignment: .trailing)
                if dimension != .session {
                    Text(group.sessions.count.formatted()).frame(width: 56, alignment: .trailing)
                }
            }
            .font(.callout.monospacedDigit())
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(selected ? "清除此筛选" : "按\(dimension.rawValue)筛选")
    }
}

private extension View {
    func usageCard() -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08))
                    .allowsHitTesting(false)
            }
    }
}

import AppKit
import ServiceManagement
import SwiftUI

struct UsagePopover: View {
    @ObservedObject var model: UsageModel
    let showDashboard: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Codex 用量")
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("正在读取")
                }
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .disabled(model.isRefreshing)
                .help("立即刷新")
                .accessibilityLabel("立即刷新")
                .keyboardShortcut("r", modifiers: .command)
            }

            if let snapshot = model.snapshot {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    VStack(spacing: 10) {
                        ForEach(snapshot.windows.indices, id: \.self) { index in
                            QuotaCard(
                                quota: snapshot.windows[index],
                                now: context.date,
                                fallbackTitle: index == 0 ? "主要额度" : "次要额度"
                            )
                        }
                    }
                }
            } else if model.readError == nil {
                Text("正在读取 Codex 额度…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }

            if let error = model.readError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button(action: showDashboard) {
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar.xaxis")
                        .foregroundStyle(.tint)
                    Text("查看用量统计")
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .controlSize(.large)

            Divider()
            HStack {
                if let snapshot = model.snapshot {
                    Text((model.readError == nil ? "更新于 " : "上次更新于 ") +
                         snapshot.fetchedAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("q", modifiers: .command)
            }

            HStack {
                Toggle("登录时启动", isOn: Binding(
                    get: { model.launchesAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                Spacer()
            }
            .font(.callout)

            if model.loginStatus == .requiresApproval || model.loginError != nil {
                HStack {
                    Text(model.loginError ?? "等待 macOS 批准")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("打开系统设置") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(.link)
                }
                .font(.caption)
            }
        }
        .padding(17)
        .frame(width: 328)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct QuotaCard: View {
    let quota: UsageWindow
    let now: Date
    let fallbackTitle: String

    private var isCurrent: Bool { quota.isCurrent(at: now) }
    private var accent: Color {
        if !isCurrent { return .secondary }
        if quota.remaining <= 10 { return .red }
        if quota.remaining <= 25 { return .orange }
        return .teal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(quota.title(fallback: fallbackTitle))
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if isCurrent {
                    Text("剩余")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(quota.remaining)%")
                        .font(.system(size: 23, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(accent)
                } else {
                    Text("待更新")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.09))
                    if isCurrent && quota.remaining > 0 {
                        Capsule()
                            .fill(accent)
                            .frame(width: geometry.size.width * Double(quota.remaining) / 100)
                    }
                }
            }
            .frame(height: 5)
            .accessibilityHidden(true)

            if let reset = quota.resetDate {
                Label {
                    Text(reset.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN"))))
                    + Text(" 重置")
                } icon: {
                    Image(systemName: "clock")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Text(countdown(until: reset))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Label("重置时间待公布", systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11))
    }

    private func countdown(until date: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return "已到重置时间，正在等待新额度" }
        let minutes = Int(ceil(seconds / 60))
        let days = minutes / 1_440
        let hours = minutes % 1_440 / 60
        let remainder = minutes % 60
        if days > 0 { return "还有 \(days) 天 \(hours) 小时" }
        if hours > 0 { return "还有 \(hours) 小时 \(remainder) 分钟" }
        return "还有 \(minutes) 分钟"
    }
}

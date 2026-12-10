import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class UsageModel: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var readError: String?
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var loginError: String?

    private static let refreshInterval: TimeInterval = 60
    private var refreshTimer: Timer?

    var launchesAtLogin: Bool {
        loginStatus == .enabled || loginStatus == .requiresApproval
    }

    func updateLoginStatus() {
        loginStatus = SMAppService.mainApp.status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        updateLoginStatus()
        guard enabled != launchesAtLogin else { return }
        loginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginError = enabled ? "无法启用登录自启。请在系统设置中检查登录项。"
                                 : "无法关闭登录自启。请在系统设置中检查登录项。"
        }
        updateLoginStatus()
    }

    func refresh() {
        guard !isRefreshing else { return }
        refreshTimer?.invalidate()
        refreshTimer = nil
        let requestedAt = Date()
        isRefreshing = true

        Task {
            defer { isRefreshing = false }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try UsageClient.fetch()
                }.value
                snapshot = result
                readError = nil

                var nextRefresh = requestedAt.addingTimeInterval(Self.refreshInterval)
                if let nextReset = result.windows.compactMap(\.resetDate)
                    .filter({ $0 > result.fetchedAt }).min() {
                    nextRefresh = min(nextRefresh, nextReset.addingTimeInterval(5))
                }
                scheduleRefresh(at: nextRefresh)
            } catch {
                readError = error.localizedDescription
                scheduleRefresh(at: Date().addingTimeInterval(Self.refreshInterval))
            }
        }
    }

    private func scheduleRefresh(at date: Date) {
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

@MainActor
final class UsageAppDelegate: NSObject, NSApplicationDelegate {
    private let model = UsageModel()
    private let dashboardModel = DashboardModel()
    private let popover = NSPopover()
    private var dashboardWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var timer: Timer?
    private var updates: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent",
                                   accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover)
        }

        let content = NSHostingController(rootView: UsagePopover(model: model, showDashboard: { [weak self] in
            self?.showDashboard()
        }))
        content.sizingOptions = [.preferredContentSize]
        popover.contentViewController = content
        popover.behavior = .transient
        popover.animates = true

        if CommandLine.arguments.contains("--enable-login") {
            model.setLaunchAtLogin(true)
        }

        updates = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusItem() }
        }
        let timer = Timer(timeInterval: 15, target: self, selector: #selector(tick),
                          userInfo: nil, repeats: true)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil
        )
        model.refresh()
        tick()
        if CommandLine.arguments.contains("--show-dashboard") {
            DispatchQueue.main.async { self.showDashboard() }
        } else if CommandLine.arguments.contains("--show"), let button = item.button {
            DispatchQueue.main.async { self.showPopover(relativeTo: button) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return false
    }

    private func showDashboard() {
        popover.performClose(nil)
        let window: NSWindow
        if let dashboardWindow {
            window = dashboardWindow
        } else {
            let controller = NSHostingController(rootView: UsageDashboard(model: dashboardModel))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 878, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.contentViewController = controller
            window.setContentSize(NSSize(width: 878, height: 660))
            window.contentMinSize = NSSize(width: 760, height: 570)
            window.title = "Codex Usage"
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("UsageDashboard")
            dashboardWindow = window
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        dashboardModel.refresh()
    }

    @objc private func didWake(_ notification: Notification) {
        model.refresh()
    }

    @objc private func tick() {
        if popover.isShown { model.updateLoginStatus() }
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let now = Date()
        let remaining = model.snapshot?.windows.filter { $0.isCurrent(at: now) }.map(\.remaining).min()
        let value = remaining.map { "\($0)%" } ?? "—"
        let hasError = model.readError != nil
        let title = hasError && remaining != nil ? "\(value)*" : value
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        if button.title != title {
            button.attributedTitle = NSAttributedString(string: title, attributes: [.font: font])
        }
        let state = remaining == nil ? "等待可用额度" : "最低剩余 \(value)"
        let label = hasError ? "Codex 用量，\(state)，刷新失败" : "Codex 用量，\(state)"
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover(relativeTo: button)
        }
    }

    private func showPopover(relativeTo button: NSStatusBarButton) {
        model.updateLoginStatus()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}

@main
enum CodexUsage {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--check-local-usage") {
            do {
                var scanner = LocalUsageScanner()
                let report = try scanner.scan()
                let usage = UsageBreakdown(entries: report.entries, period: .all, project: nil, model: nil)
                print("tokens=\(usage.tokens.total) input=\(usage.tokens.input) cached=\(usage.tokens.cached) output=\(usage.tokens.output) reasoning=\(usage.tokens.reasoning) projects=\(usage.projects.count) models=\(usage.models.count) sessions=\(usage.sessions.count) skipped=\(report.skippedFiles)")
                for group in usage.models { print("model=\(group.label) tokens=\(group.tokens.total)") }
                return
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        if CommandLine.arguments.contains("--check-usage") {
            do {
                let result = try UsageClient.fetch()
                let formatter = ISO8601DateFormatter()
                formatter.timeZone = .autoupdatingCurrent
                for window in result.windows {
                    let reset = window.resetDate.map { formatter.string(from: $0) } ?? "未知"
                    print("\(window.title(fallback: "额度"))  剩余 \(window.remaining)%  重置 \(reset)")
                }
                return
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        if CommandLine.arguments.contains("--login-status") {
            switch SMAppService.mainApp.status {
            case .enabled: print("enabled")
            case .notRegistered: print("not registered")
            case .notFound: print("not found")
            case .requiresApproval: print("requires approval")
            @unknown default: print("unknown")
            }
            return
        }
        let app = NSApplication.shared
        let delegate = UsageAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

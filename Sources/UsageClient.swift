import Darwin
import Foundation

struct UsageWindow: Decodable, Sendable {
    let usedPercent: Int
    let windowDurationMins: Int?
    let resetsAt: TimeInterval?

    var remaining: Int { 100 - min(100, max(0, usedPercent)) }
    var resetDate: Date? { resetsAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }

    func isCurrent(at date: Date) -> Bool {
        resetDate.map { $0 > date } ?? true
    }

    func title(fallback: String) -> String {
        guard let minutes = windowDurationMins, minutes > 0 else { return fallback }
        switch minutes {
        case 10_080: return "一周额度"
        case let value where value.isMultiple(of: 1_440): return "\(value / 1_440) 天额度"
        case let value where value.isMultiple(of: 60): return "\(value / 60) 小时额度"
        default: return "\(minutes) 分钟额度"
        }
    }
}

struct UsageSnapshot: Sendable {
    let windows: [UsageWindow]
    let fetchedAt: Date
}

private struct LimitBucket: Decodable {
    let primary: UsageWindow?
    let secondary: UsageWindow?
}

private struct RateLimits: Decodable {
    let rateLimits: LimitBucket?
    let rateLimitsByLimitId: [String: LimitBucket]?
}

enum UsageError: LocalizedError {
    case missingCLI, signIn, timedOut, disconnected, invalidResponse, unavailable, noQuota

    var errorDescription: String? {
        switch self {
        case .missingCLI: return "找不到本机的 Codex CLI。"
        case .signIn: return "请先用 ChatGPT 账号登录 Codex，再点刷新。"
        case .timedOut: return "读取额度超时。"
        case .disconnected: return "无法连接本地 Codex。"
        case .invalidResponse: return "Codex 返回了无法识别的额度数据。"
        case .unavailable: return "Codex 暂时无法提供额度。"
        case .noQuota: return "当前账号没有返回可显示的额度窗口。"
        }
    }

    static func serverError(_ message: String) -> Self {
        let message = message.lowercased()
        let authHints = ["authentication", "auth token", "not logged in", "sign in", "unauthorized",
                         "chatgpt auth", "chatgpt login", "api key", "401 unauthorized"]
        return authHints.contains(where: message.contains) ? .signIn : .unavailable
    }
}

enum UsageClient {
    static func fetch() throws -> UsageSnapshot {
        let cli = try executable()
        let rpc = try LocalRPC(executable: cli)

        _ = try rpc.call(id: 1, method: "initialize", params: [
            "clientInfo": [
                "name": "codex_usage_menu",
                "title": "Codex Usage",
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1.1",
            ],
        ])
        try rpc.send(["method": "initialized"])

        let result = try rpc.call(id: 2, method: "account/rateLimits/read")
        let limits: RateLimits
        do {
            let data = try JSONSerialization.data(withJSONObject: result)
            limits = try JSONDecoder().decode(RateLimits.self, from: data)
        } catch {
            throw UsageError.invalidResponse
        }
        let bucket = limits.rateLimitsByLimitId?["codex"] ?? limits.rateLimits
        let windows = [bucket?.primary, bucket?.secondary].compactMap { $0 }
        guard !windows.isEmpty else { throw UsageError.noQuota }
        return UsageSnapshot(windows: windows, fetchedAt: Date())
    }

    private static func executable() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let relativeBundledCLI = "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let pathDirectories = (environment["PATH"] ?? "").split(separator: ":")
            .map(String.init).filter { $0.hasPrefix("/") }

        var candidates: [String] = []
        candidates.append(contentsOf: pathDirectories.map { "\($0)/codex" })
        candidates.append(contentsOf: ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"])
        candidates.append(home.appendingPathComponent(".local/bin/codex").path)

        for directory in ["/Applications", home.appendingPathComponent("Applications").path] {
            for appName in ["ChatGPT.app", "Codex.app"] {
                candidates.append("\(directory)/\(appName)/\(relativeBundledCLI)")
            }
        }
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw UsageError.missingCLI
        }
        return URL(fileURLWithPath: path)
    }
}

private final class LocalRPC {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private let deadline = DispatchTime.now() + .seconds(18)

    init(executable: URL) throws {
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw UsageError.disconnected
        }
        let descriptor = input.fileHandleForWriting.fileDescriptor
        guard fcntl(descriptor, F_SETNOSIGPIPE, 1) != -1 else {
            process.terminate()
            throw UsageError.disconnected
        }
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func send(_ message: [String: Any]) throws {
        var bytes = try JSONSerialization.data(withJSONObject: message)
        bytes.append(0x0A)
        do {
            try input.fileHandleForWriting.write(contentsOf: bytes)
        } catch {
            throw UsageError.disconnected
        }
    }

    func call(id: Int, method: String, params: [String: Any]? = nil) throws -> [String: Any] {
        var message: [String: Any] = ["method": method, "id": id]
        message["params"] = params
        try send(message)
        while true {
            let line = try readLine()
            guard let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  reply["id"] as? Int == id,
                  reply["method"] == nil else { continue }
            if let error = reply["error"] as? [String: Any] {
                throw UsageError.serverError(error["message"] as? String ?? "")
            }
            guard let result = reply["result"] as? [String: Any] else { throw UsageError.invalidResponse }
            return result
        }
    }

    private func readLine() throws -> Data {
        let descriptor = output.fileHandleForReading.fileDescriptor
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw UsageError.timedOut }

            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.prefix(upTo: newline)
                buffer.removeSubrange(...newline)
                return line
            }
            guard buffer.count < 1_048_576 else { throw UsageError.invalidResponse }

            let waitMilliseconds = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
            var fd = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&fd, 1, Int32(waitMilliseconds))
            if ready == 0 { throw UsageError.timedOut }
            if ready < 0 {
                if errno == EINTR { continue }
                throw UsageError.disconnected
            }

            var chunk = [UInt8](repeating: 0, count: 16_384)
            let count = chunk.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw UsageError.disconnected }
            buffer.append(contentsOf: chunk.prefix(count))
        }
    }
}

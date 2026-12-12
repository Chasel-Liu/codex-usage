import Foundation
import SQLite3

struct TokenTotals: Decodable, Sendable {
    var input = 0
    var cached = 0
    var output = 0
    var reasoning = 0
    var total = 0

    private enum CodingKeys: String, CodingKey {
        case input = "input_tokens", cached = "cached_input_tokens", output = "output_tokens"
        case reasoning = "reasoning_output_tokens", total = "total_tokens"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        input = max(0, try values.decodeIfPresent(Int.self, forKey: .input) ?? 0)
        cached = min(input, max(0, try values.decodeIfPresent(Int.self, forKey: .cached) ?? 0))
        output = max(0, try values.decodeIfPresent(Int.self, forKey: .output) ?? 0)
        reasoning = max(0, try values.decodeIfPresent(Int.self, forKey: .reasoning) ?? 0)
        let reported = try values.decodeIfPresent(Int.self, forKey: .total) ?? 0
        total = reported > 0 ? reported : input + output
    }

    mutating func add(_ other: Self) {
        input += other.input
        cached += other.cached
        output += other.output
        reasoning += other.reasoning
        total += other.total
    }

    func subtracting(_ other: Self) -> Self {
        var result = Self()
        result.input = max(0, input - other.input)
        result.cached = min(result.input, max(0, cached - other.cached))
        result.output = max(0, output - other.output)
        result.reasoning = max(0, reasoning - other.reasoning)
        result.total = max(0, total - other.total)
        return result
    }
}

struct UsageProject: Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let path: String?
}

struct LocalUsageEntry: Sendable {
    let date: Date
    let project: UsageProject
    let model: String?
    let session: String
    let tokens: TokenTotals
}

struct LocalUsageReport: Sendable {
    let entries: [LocalUsageEntry]
    let sessionNames: [String: String]
    let checkedAt: Date
    let skippedFiles: Int
}

actor LocalUsageStore {
    private var scanner = LocalUsageScanner()

    func refresh() throws -> LocalUsageReport { try scanner.scan() }
}

struct LocalUsageScanner {
    private let home: URL
    private var files: [URL: RolloutFile] = [:]
    private let decoder = JSONDecoder()
    private let fractionalISO = ISO8601DateFormatter()
    private let wholeISO = ISO8601DateFormatter()

    init(home: URL? = nil) {
        self.home = home ?? ProcessInfo.processInfo.environment["CODEX_HOME"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    mutating func scan() throws -> LocalUsageReport {
        let manager = FileManager.default
        var discovered = Set<URL>()
        var failures = 0
        for folder in ["sessions", "archived_sessions"] {
            let directory = home.appendingPathComponent(folder, isDirectory: true)
            guard manager.fileExists(atPath: directory.path) else { continue }
            guard let iterator = manager.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in failures += 1; return true }
            ) else {
                failures += 1
                continue
            }
            for case let url as URL in iterator where url.pathExtension == "jsonl" {
                let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if info?.isRegularFile == true && info?.isSymbolicLink != true { discovered.insert(url) }
            }
        }

        files = files.filter { discovered.contains($0.key) || failures > 0 }
        for url in discovered {
            do {
                let attrs = try manager.attributesOfItem(atPath: url.path)
                guard let size = (attrs[.size] as? NSNumber)?.uint64Value,
                      let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                      let changed = attrs[.modificationDate] as? Date else { continue }
                var file = files.removeValue(forKey: url) ?? RolloutFile()
                defer { files[url] = file }
                if file.inode != inode || size < file.offset ||
                    (size == file.offset && file.changedAt != changed) {
                    file = RolloutFile()
                    file.inode = inode
                }
                if size > file.offset {
                    try file.read(url, limit: size, decoder: decoder, parseDate: parseDate)
                }
                file.changedAt = changed
            } catch {
                failures += 1
            }
        }

        if failures > 0 && files.values.allSatisfy({ $0.entries.isEmpty }) {
            throw CocoaError(.fileReadNoPermission, userInfo: [
                NSLocalizedDescriptionKey: "暂时无法读取本机的 Codex 会话记录。",
            ])
        }

        let index = ProjectIndex(home: home)
        var resolver = ProjectResolver(index: index)
        let ordered = files.sorted {
            if $0.value.changedAt != $1.value.changedAt { return $0.value.changedAt > $1.value.changedAt }
            if $0.value.offset != $1.value.offset { return $0.value.offset > $1.value.offset }
            return $0.key.path < $1.key.path
        }
        var sessions = Set<String>()
        var responses = Set<String>()
        var entries: [LocalUsageEntry] = []
        for (url, file) in ordered {
            let session = file.sessionID ?? url.deletingPathExtension().lastPathComponent
            guard sessions.insert(session).inserted else { continue }
            for row in file.entries {
                if let response = row.response, !responses.insert(response).inserted { continue }
                let project = resolver.resolve(session: session, directory: row.directory)
                entries.append(LocalUsageEntry(date: row.date, project: project, model: row.model,
                                               session: session, tokens: row.tokens))
            }
        }

        return LocalUsageReport(entries: entries, sessionNames: index.sessionNames,
                                checkedAt: .now, skippedFiles: failures)
    }

    private func parseDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        return fractionalISO.date(from: string) ?? wholeISO.date(from: string)
    }
}

private struct RolloutFile {
    var inode: UInt64?
    var changedAt: Date = .distantPast
    var offset: UInt64 = 0
    var sessionID: String?
    var entries: [RolloutEntry] = []

    private var sessionCreated: Date?
    private var directory: String?
    private var turnModel: String?
    private var previousCounter: TokenTotals?
    private var directSinceCounter = TokenTotals()
    private var seenResponses = Set<String>()
    private var pendingLine = Data()
    private var skippingLine = false

    mutating func read(_ url: URL, limit: UInt64, decoder: JSONDecoder,
                       parseDate: (String?) -> Date?) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        while offset < limit {
            let bytesToRead = Int(min(limit - offset, 65_536))
            guard let chunk = try handle.read(upToCount: bytesToRead), !chunk.isEmpty else { break }
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 0x0A) {
                consume(chunk[start..<newline], complete: true, decoder: decoder, parseDate: parseDate)
                start = newline + 1
            }
            consume(chunk[start...], complete: false, decoder: decoder, parseDate: parseDate)
            offset += UInt64(chunk.count)
        }
    }

    private mutating func consume(_ segment: Data, complete: Bool, decoder: JSONDecoder,
                                  parseDate: (String?) -> Date?) {
        if !skippingLine {
            if pendingLine.count + segment.count > 2_097_152 {
                pendingLine.removeAll()
                skippingLine = true
            } else if !segment.isEmpty {
                pendingLine.append(segment)
            }
        }
        guard complete else { return }
        if !skippingLine { processLine(decoder: decoder, parseDate: parseDate) }
        pendingLine.removeAll(keepingCapacity: true)
        skippingLine = false
    }

    private mutating func processLine(decoder: JSONDecoder, parseDate: (String?) -> Date?) {
        guard RolloutEnvelope.markers.contains(where: { pendingLine.range(of: $0) != nil }),
              let line = try? decoder.decode(RolloutEnvelope.self, from: pendingLine) else { return }
        let p = line.payload
        switch line.type {
        case "session_meta":
            sessionID = p.id ?? p.sessionID ?? sessionID
            sessionCreated = parseDate(p.timestamp) ?? parseDate(line.timestamp) ?? sessionCreated
            directory = p.cwd ?? directory
        case "turn_context":
            directory = p.cwd ?? directory
            turnModel = p.model
        case "token_usage_record":
            guard let usage = p.usage, usage.total > 0 else { return }
            if let response = p.responseID, !seenResponses.insert(response).inserted { return }
            directSinceCounter.add(usage)
            if let sessionID, let origin = p.threadID, sessionID != origin { return }
            append(usage, at: parseDate(line.timestamp), model: p.model, response: p.responseID)
        case "event_msg":
            guard p.type == "token_count", let info = p.info,
                  let total = info.totalTokenUsage else { return }
            if total.total == previousCounter?.total { return }

            // Older rollouts only have cumulative counters. Current rollouts also persist the
            // response usage just before each counter. Attribute only the unrecorded difference.
            let delta: TokenTotals
            if let previousCounter, total.total >= previousCounter.total {
                delta = total.subtracting(previousCounter)
            } else {
                delta = info.lastTokenUsage ?? total
            }
            previousCounter = total
            let residual = delta.subtracting(directSinceCounter)
            directSinceCounter = TokenTotals()
            append(residual, at: parseDate(line.timestamp), model: turnModel, response: nil)
        default:
            break
        }
    }

    private mutating func append(_ usage: TokenTotals, at date: Date?, model: String?, response: String?) {
        guard usage.total > 0, let date, sessionCreated.map({ date >= $0 }) ?? true else { return }
        entries.append(RolloutEntry(date: date, directory: directory,
                                    model: model.flatMap { $0.isEmpty ? nil : $0 },
                                    response: response, tokens: usage))
    }
}

private struct RolloutEntry {
    let date: Date
    let directory: String?
    let model: String?
    let response: String?
    let tokens: TokenTotals
}

private struct RolloutEnvelope: Decodable {
    static let markers = ["\"session_meta\"", "\"turn_context\"", "\"token_usage_record\"", "\"token_count\""]
        .map { Data($0.utf8) }

    let type: String
    let timestamp: String?
    let payload: Payload

    struct Payload: Decodable {
        let type: String?
        let id: String?
        let sessionID: String?
        let threadID: String?
        let responseID: String?
        let timestamp: String?
        let cwd: String?
        let model: String?
        let usage: TokenTotals?
        let info: Counter?

        enum CodingKeys: String, CodingKey {
            case type, id, timestamp, cwd, model, usage, info
            case sessionID = "session_id", threadID = "thread_id", responseID = "response_id"
        }
    }

    struct Counter: Decodable {
        let totalTokenUsage: TokenTotals?
        let lastTokenUsage: TokenTotals?

        enum CodingKeys: String, CodingKey {
            case totalTokenUsage = "total_token_usage", lastTokenUsage = "last_token_usage"
        }
    }
}

private struct ProjectIndex {
    var assigned: [String: String] = [:]
    var projects: [String: UsageProject] = [:]
    var roots: [(path: String, project: String)] = []
    var sessionNames: [String: String] = [:]

    init(home: URL) {
        let manager = FileManager.default
        let urls = (try? manager.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
        let databases = urls.compactMap { url -> (Int, URL)? in
            let file = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", file.hasPrefix("state_"),
                  let version = Int(file.dropFirst(6)) else { return nil }
            return (version, url)
        }.sorted { $0.0 > $1.0 }
        guard let url = databases.first?.1 else { return }

        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return }
        sqlite3_busy_timeout(database, 250)

        var paths: [String: String] = [:]
        readRows(database, "SELECT project_id, path FROM project_roots ORDER BY position") { project, path in
            let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
            if paths[project] == nil { paths[project] = normalized }
            roots.append((normalized, project))
        }
        roots.sort { $0.path.count > $1.path.count }

        readRows(database, "SELECT id, name FROM projects") { id, name in
            let path = paths[id]
            let label = name.isEmpty ? path.map { URL(fileURLWithPath: $0).lastPathComponent } : name
            projects[id] = UsageProject(id: "project:" + id, name: label ?? "未命名项目", path: path)
        }

        readRows(database, "SELECT id, project_id FROM threads WHERE project_id IS NOT NULL") {
            assigned[$0] = $1
        }
        readRows(database, "SELECT id, TRIM(title) FROM threads WHERE TRIM(title) <> ''") {
            sessionNames[$0] = $1
        }
        readRows(database, "SELECT id, TRIM(name) FROM threads WHERE TRIM(name) <> ''") {
            sessionNames[$0] = $1
        }
    }

    private func readRows(_ database: OpaquePointer?, _ query: String,
                          handle: (String, String) -> Void) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let first = sqlite3_column_text(statement, 0), let second = sqlite3_column_text(statement, 1) {
                handle(String(cString: first), String(cString: second))
            }
        }
    }
}

private struct ProjectResolver {
    let index: ProjectIndex
    private var byDirectory: [String: UsageProject] = [:]

    init(index: ProjectIndex) { self.index = index }

    mutating func resolve(session: String, directory: String?) -> UsageProject {
        if let id = index.assigned[session], let project = index.projects[id] { return project }
        guard let directory, directory.hasPrefix("/") else {
            return UsageProject(id: "unknown", name: "未记录项目", path: nil)
        }
        if let project = byDirectory[directory] { return project }

        let url = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        let git = gitProject(containing: url)
        if let explicit = index.roots.first(where: { root in
            let prefix = root.path == "/" ? root.path : root.path + "/"
            return url.path == root.path || url.path.hasPrefix(prefix)
                || git.map { $0.path == root.path || $0.path.hasPrefix(prefix) } == true
        }), let project = index.projects[explicit.project] {
            byDirectory[directory] = project
            return project
        }
        let root = git ?? url
        let project = UsageProject(id: "directory:" + root.path, name: root.lastPathComponent,
                                   path: root.path)
        byDirectory[directory] = project
        return project
    }

    private func gitProject(containing directory: URL) -> URL? {
        var current = directory
        while current.path != "/" {
            let marker = current.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue { return current }
                return linkedRepository(marker: marker, worktree: current) ?? current
            }
            current.deleteLastPathComponent()
        }
        return nil
    }

    private func linkedRepository(marker: URL, worktree: URL) -> URL? {
        guard let handle = try? FileHandle(forReadingFrom: marker) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 4_096),
              let markerText = String(data: bytes, encoding: .utf8),
              markerText.hasPrefix("gitdir:") else { return nil }
        let path = markerText.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = URL(fileURLWithPath: path, relativeTo: worktree).standardizedFileURL
        let worktrees = metadata.deletingLastPathComponent()
        let git = worktrees.deletingLastPathComponent()
        guard worktrees.lastPathComponent == "worktrees", git.lastPathComponent == ".git" else { return nil }
        return git.deletingLastPathComponent()
    }
}

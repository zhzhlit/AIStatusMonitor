// AIStatusMonitor v2 — floating window showing Codex / Antigravity / Muse states.
//
// v2 reads each app's native local state instead of reconstructing state from
// hook events (v1): Codex state SQLite + rollout logs, Antigravity
// conversation_summaries.db + brain transcripts. Muse has no local state
// store, so it still uses Muse self-reports (~/.ai-status-probe/muse-events.jsonl).
// Local read-only files, no network, no screen capture. Accessibility is
// used only for Antigravity exact-session jump (optional, user-granted).
//
// Core models/monitors adapted from AITrafficLight (MIT License,
// Copyright (c) 2026 AITrafficLight Contributors,
// https://github.com/Wuyf5275/AITrafficLight). See README.md.
//
// Build (single file, AppKit, macOS 13+ APIs only):
//   swiftc -O -target arm64-apple-macos13.0 -lsqlite3 -o AIStatusMonitor main.swift
// (-lsqlite3 links the system SQLite3 C library used via `import SQLite3`.)

import AppKit
import ApplicationServices
import Foundation
import ServiceManagement
import SQLite3

/// Button that responds to the first click even when the panel's app is
/// inactive (otherwise the click only activates and appears swallowed).
final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

let appVersion = "1.0.0"

// MARK: - Models (adapted from AITrafficLight)

enum AIApp: String, Codable, CaseIterable, Sendable {
    case antigravity
    case codex
    case muse

    var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        case .muse: return "Muse"
        }
    }

    var shortTag: String {
        switch self {
        case .antigravity: return "Gemini"
        case .codex: return "Codex"
        case .muse: return "Muse"
        }
    }
}

enum TaskLightState: String, Codable, CaseIterable, Sendable {
    case red
    case green
    case yellow

    var priority: Int {
        switch self {
        case .red: return 0
        case .green: return 1
        case .yellow: return 2
        }
    }

    var displayTitle: String {
        switch self {
        case .red: return "待处理"
        case .green: return "已完成 · 未读"
        case .yellow: return "进行中"
        }
    }
}

enum RawConversationStatus: Equatable, Sendable {
    case needsInput(reason: String, stamp: TimeInterval)
    case running
    case completed(stamp: TimeInterval)
    case idle(stamp: TimeInterval)
}

struct ObservedConversation: Equatable, Sendable {
    let app: AIApp
    let conversationId: String
    let title: String
    let subtitle: String
    let rawStatus: RawConversationStatus
    let updatedAt: Date
    let projectName: String?
    let preview: String
    let currentTool: String  // Chinese action label while running, e.g. 跑命令中

    var uniqueKey: String {
        "\(app.rawValue):\(conversationId)"
    }

    init(
        app: AIApp,
        conversationId: String,
        title: String,
        subtitle: String,
        rawStatus: RawConversationStatus,
        updatedAt: Date,
        projectName: String? = nil,
        preview: String = "",
        currentTool: String = ""
    ) {
        self.app = app
        self.conversationId = conversationId
        self.title = title
        self.subtitle = subtitle
        self.rawStatus = rawStatus
        self.updatedAt = updatedAt
        self.projectName = projectName
        self.preview = preview
        self.currentTool = currentTool
    }
}

struct TaskItem: Identifiable, Equatable, Sendable {
    let uniqueKey: String
    let app: AIApp
    let conversationId: String
    let title: String
    let subtitle: String
    let state: TaskLightState
    let stateTimestamp: TimeInterval
    let updatedAt: Date
    let projectName: String?
    let preview: String
    let currentTool: String

    var id: String { uniqueKey }

    init(
        uniqueKey: String,
        app: AIApp,
        conversationId: String,
        title: String,
        subtitle: String,
        state: TaskLightState,
        stateTimestamp: TimeInterval,
        updatedAt: Date,
        projectName: String? = nil,
        preview: String = "",
        currentTool: String = ""
    ) {
        self.uniqueKey = uniqueKey
        self.app = app
        self.conversationId = conversationId
        self.title = title
        self.subtitle = subtitle
        self.state = state
        self.stateTimestamp = stateTimestamp
        self.updatedAt = updatedAt
        self.projectName = projectName
        self.preview = preview
        self.currentTool = currentTool
    }
}

/// Map a raw tool name to a short Chinese action label for row subtitles.
func currentToolLabel(app: AIApp, toolName: String) -> String {
    var name = toolName.lowercased()
    if let dot = name.lastIndex(of: ".") {
        name = String(name[name.index(after: dot)...])
    }
    if name.isEmpty { return "" }
    if name.contains("request_user_input") || name == "ask_question"
        || name == "ask_user_question" {
        return "等你回答"
    }
    switch app {
    case .codex:
        if name.contains("exec") || name.contains("shell") || name.contains("command") {
            return "跑命令中"
        }
        if name.contains("apply_patch") || name.contains("edit") || name.contains("write") {
            return "改文件中"
        }
        if name.contains("web_search") || name.contains("search") { return "搜索中" }
        if name.contains("view_image") { return "看图中" }
        if name.contains("update_plan") { return "更新计划中" }
        if name.contains("view") || name.contains("read") || name.contains("open") {
            return "读文件中"
        }
    case .antigravity:
        if name.contains("run_command") || name.contains("command") { return "跑命令中" }
        if name.contains("write_file") || name.contains("edit_file")
            || name.contains("replace_file") {
            return "改文件中"
        }
        if name.contains("view_file") || name.contains("read") { return "读文件中" }
        if name.contains("search") || name.contains("grep") { return "搜索中" }
        if name.contains("browser") { return "操作浏览器中" }
    case .muse:
        return ""
    }
    return name + "中"
}

extension AIApp {
    var bundleAppName: String {
        switch self {
        case .codex: return "ChatGPT"
        case .muse: return "Muse"
        case .antigravity: return "Antigravity"
        }
    }
    var brandColor: NSColor {
        switch self {
        case .codex: return NSColor(calibratedRed: 0.05, green: 0.55, blue: 0.45, alpha: 1)
        case .muse: return NSColor(calibratedRed: 0.45, green: 0.30, blue: 0.95, alpha: 1)
        case .antigravity: return NSColor(calibratedRed: 0.15, green: 0.45, blue: 0.95, alpha: 1)
        }
    }
}

extension TaskLightState {
    var pillLabel: String {
        switch self {
        case .red: return "等你处理"
        case .yellow: return "运行中"
        case .green: return "已完成"
        }
    }
    var color: NSColor {
        switch self {
        case .red: return NSColor.systemOrange
        case .yellow: return NSColor.systemBlue
        case .green: return NSColor.systemGreen
        }
    }
}

struct PersistedState: Codable, Equatable, Sendable {
    var baselineTimestamp: TimeInterval
    var acknowledgedCompletedStamps: [String: TimeInterval]
    var dismissedRedStamps: [String: TimeInterval]

    init(
        baselineTimestamp: TimeInterval = Date().timeIntervalSince1970,
        acknowledgedCompletedStamps: [String: TimeInterval] = [:],
        dismissedRedStamps: [String: TimeInterval] = [:]
    ) {
        self.baselineTimestamp = baselineTimestamp
        self.acknowledgedCompletedStamps = acknowledgedCompletedStamps
        self.dismissedRedStamps = dismissedRedStamps
    }
}

enum DateParsing {
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let sqliteFractionalFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSXXXXX"
        return f
    }()

    private static let sqliteBasicFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ssXXXXX"
        return f
    }()

    static func parse(_ string: String?) -> Date? {
        guard let raw = string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let d = isoFormatterWithFractional.date(from: raw) { return d }
        if let d = isoFormatterBasic.date(from: raw) { return d }
        if let d = sqliteFractionalFormatter.date(from: raw) { return d }
        if let d = sqliteBasicFormatter.date(from: raw) { return d }
        // Handle space separator without fractional 6-digit precision (e.g. .123 or no fractional)
        let tReplaced = raw.replacingOccurrences(of: " ", with: "T")
        if let d = isoFormatterWithFractional.date(from: tReplaced) { return d }
        if let d = isoFormatterBasic.date(from: tReplaced) { return d }
        return nil
    }

    static func cleanTitle(_ raw: String?, fallback: String, maxLength: Int = 56) -> String {
        guard let raw else { return fallback }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return fallback }
        if collapsed.count <= maxLength {
            return collapsed
        }
        let end = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return String(collapsed[..<end]) + "…"
    }
}

enum SQLiteValue: Sendable, Equatable {
    case text(String)
    case integer(Int64)
    case double(Double)
    case blob(Data)
    case null

    var stringValue: String? {
        switch self {
        case .text(let value): return value
        case .integer(let value): return String(value)
        case .double(let value): return String(value)
        case .blob, .null: return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .integer(let value): return value
        case .double(let value): return Int64(value)
        case .text(let value): return Int64(value)
        case .blob, .null: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .integer(let value): return Double(value)
        case .text(let value): return Double(value)
        case .blob, .null: return nil
        }
    }

    var dataValue: Data? {
        switch self {
        case .blob(let data): return data
        default: return nil
        }
    }
}

final class SQLiteReader: @unchecked Sendable {
    init() {}

    /// Opens a SQLite database in strict read-only mode and returns rows keyed by column name.
    /// Returns an empty array if the database does not exist or cannot be queried.
    func query(databasePath: String, sql: String) -> [[String: SQLiteValue]] {
        queryOptional(databasePath: databasePath, sql: sql) ?? []
    }

    /// Opens a SQLite database in strict read-only mode and returns rows keyed by column name.
    /// Returns `[]` if the database does not exist or yields zero rows; returns `nil` if a transient
    /// open/prepare/step error occurred so callers can retain their last good snapshot.
    func queryOptional(databasePath: String, sql: String) -> [[String: SQLiteValue]]? {
        guard FileManager.default.fileExists(atPath: databasePath) else {
            return []
        }

        if let rows = executeReadOnlyQuery(target: databasePath, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, sql: sql) {
            return rows
        }

        // In WAL mode, once the writer checkpoints and deletes -shm/-wal while idle,
        // plain SQLITE_OPEN_READONLY fails sqlite3_prepare_v2 with SQLITE_CANTOPEN (14).
        // When no non-empty -wal file exists, all committed data lives in the main DB file,
        // so opening with mode=ro&immutable=1 reads safely without writing -shm.
        if isWalAbsentOrEmpty(forDatabasePath: databasePath) {
            let uri = URL(fileURLWithPath: databasePath).absoluteString + "?mode=ro&immutable=1"
            if let rows = executeReadOnlyQuery(
                target: uri,
                flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
                sql: sql
            ) {
                return rows
            }
        }

        return nil
    }

    private func isWalAbsentOrEmpty(forDatabasePath path: String) -> Bool {
        let walPath = path + "-wal"
        guard FileManager.default.fileExists(atPath: walPath) else {
            return true
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: walPath),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value == 0
    }

    private func executeReadOnlyQuery(target: String, flags: Int32, sql: String) -> [[String: SQLiteValue]]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(target, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, 1000)
        _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let columnCount = sqlite3_column_count(stmt)
        let columnNames: [String] = (0..<columnCount).map { idx in
            if let cName = sqlite3_column_name(stmt, idx) {
                return String(cString: cName)
            }
            return "col_\(idx)"
        }

        var rows: [[String: SQLiteValue]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var row: [String: SQLiteValue] = [:]
                row.reserveCapacity(Int(columnCount))
                for idx in 0..<columnCount {
                    let name = columnNames[Int(idx)]
                    switch sqlite3_column_type(stmt, idx) {
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, idx) {
                            row[name] = .text(String(cString: ptr))
                        } else {
                            row[name] = .null
                        }
                    case SQLITE_INTEGER:
                        row[name] = .integer(sqlite3_column_int64(stmt, idx))
                    case SQLITE_FLOAT:
                        row[name] = .double(sqlite3_column_double(stmt, idx))
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(stmt, idx))
                        if count > 0, let ptr = sqlite3_column_blob(stmt, idx) {
                            row[name] = .blob(Data(bytes: ptr, count: count))
                        } else {
                            row[name] = .blob(Data())
                        }
                    default:
                        row[name] = .null
                    }
                }
                rows.append(row)
            } else if rc == SQLITE_DONE {
                return rows
            } else {
                return nil
            }
        }
    }
}

final class TailFileReader: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let path: String
        let mtime: TimeInterval
        let size: UInt64
        let maxBytes: UInt64
    }

    private struct CacheEntry {
        let lines: [String]
        let estimatedBytes: Int
        var lastAccessTick: UInt64
    }

    private let lock = NSLock()
    private var cache: [CacheKey: CacheEntry] = [:]
    private var totalCachedBytes: Int = 0
    private var accessCounter: UInt64 = 0
    private let maxCachedFiles: Int
    private let maxCachedBytes: Int

    init(maxCachedFiles: Int = 128, maxCachedBytes: Int = 24 * 1024 * 1024) {
        self.maxCachedFiles = max(1, maxCachedFiles)
        self.maxCachedBytes = max(1024, maxCachedBytes)
    }

    var currentCachedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalCachedBytes
    }

    func readTailLines(atPath path: String, maxBytes: UInt64 = 65_536) -> (lines: [String], mtime: TimeInterval?) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return ([], nil)
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return readTailLines(atPath: path, mtime: mtime, size: size, maxBytes: maxBytes)
    }

    /// Expands backward (`initialBytes` -> 4x -> ... -> `maxBytes`) only when none of `matchAnyOf`
    /// markers appear in the current chunk, ensuring lifecycle markers in multi-MB rollouts are found.
    func readTailLinesUntilMatch(
        atPath path: String,
        initialBytes: UInt64 = 65_536,
        maxBytes: UInt64 = 16_777_216,
        matchAnyOf markers: [String]
    ) -> (lines: [String], mtime: TimeInterval?) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return ([], nil)
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0

        var window = initialBytes
        while true {
            let cappedWindow = min(window, maxBytes)
            let result = readTailLines(atPath: path, mtime: mtime, size: size, maxBytes: cappedWindow)
            if size <= cappedWindow || cappedWindow >= maxBytes || markers.isEmpty {
                return result
            }
            let matched = result.lines.contains { line in
                markers.contains { marker in line.contains(marker) }
            }
            if matched {
                return result
            }
            window = cappedWindow * 4
        }
    }

    private func readTailLines(atPath path: String, mtime: TimeInterval, size: UInt64, maxBytes: UInt64) -> (lines: [String], mtime: TimeInterval?) {
        let effectiveMaxBytes = min(maxBytes, max(size, 1))
        let key = CacheKey(path: path, mtime: mtime, size: size, maxBytes: effectiveMaxBytes)

        lock.lock()
        if var cached = cache[key] {
            accessCounter &+= 1
            cached.lastAccessTick = accessCounter
            cache[key] = cached
            lock.unlock()
            return (cached.lines, mtime)
        }
        lock.unlock()

        guard let handle = FileHandle(forReadingAtPath: path) else {
            return ([], mtime)
        }
        defer { try? handle.close() }

        let offset: UInt64 = size > maxBytes ? (size - maxBytes) : 0
        if offset > 0 {
            do {
                try handle.seek(toOffset: offset)
            } catch {
                return ([], mtime)
            }
        }

        let data: Data
        do {
            data = try handle.readToEnd() ?? Data()
        } catch {
            return ([], mtime)
        }

        // Slice past the first newline at byte level BEFORE UTF-8 decoding so seeking into
        // the middle of a multi-byte UTF-8 sequence does not corrupt the remaining lines.
        var slice = data
        var droppedPartialFirstLine = false
        if offset > 0 {
            if let firstNL = data.firstIndex(of: 0x0A) {
                slice = data[data.index(after: firstNL)...]
                droppedPartialFirstLine = true
            }
        }

        let rawText = String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self)
        var lines = rawText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if offset > 0, !droppedPartialFirstLine, !lines.isEmpty {
            lines.removeFirst()
        }

        let entryBytes = slice.count
        if entryBytes <= maxCachedBytes / 2 {
            lock.lock()
            accessCounter &+= 1
            if let existing = cache[key] {
                totalCachedBytes = max(0, totalCachedBytes - existing.estimatedBytes)
            }
            while (totalCachedBytes + entryBytes > maxCachedBytes || cache.count >= maxCachedFiles),
                  let victim = cache.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick }) {
                totalCachedBytes = max(0, totalCachedBytes - victim.value.estimatedBytes)
                cache.removeValue(forKey: victim.key)
            }
            cache[key] = CacheEntry(lines: lines, estimatedBytes: entryBytes, lastAccessTick: accessCounter)
            totalCachedBytes += entryBytes
            lock.unlock()
        }

        return (lines, mtime)
    }

    /// Reads the first few KB of a file for title/metadata fallback if needed.
    func readHeadLines(atPath path: String, maxBytes: Int = 16_384) -> [String] {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return []
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()

        // Trim incomplete trailing line at byte level BEFORE UTF-8 decoding.
        var slice = data
        var trimmedPartialLast = false
        if data.count == maxBytes, let lastNL = data.lastIndex(of: 0x0A) {
            slice = data[..<lastNL]
            trimmedPartialLast = true
        }

        let rawText = String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self)
        var lines = rawText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if data.count == maxBytes, !trimmedPartialLast, !lines.isEmpty {
            lines.removeLast()
        }
        return lines
    }
}

final class StateStore: @unchecked Sendable {
    let storageURL: URL
    private let lock = NSLock()
    private var state: PersistedState
    private var previouslyActiveKeys: Set<String> = []

    static func defaultStorageURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ai-status-probe", isDirectory: true)
            .appendingPathComponent("v2-state.json", isDirectory: false)
    }

    init(storageURL: URL = StateStore.defaultStorageURL(), initialNow: Date = Date()) {
        self.storageURL = storageURL
        if let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            self.state = decoded
        } else {
            self.state = PersistedState(baselineTimestamp: initialNow.timeIntervalSince1970 - 2 * 3600)
            saveLocked()
        }
    }

    var currentPersistedState: PersistedState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func reconcile(observed: [ObservedConversation]) -> [TaskItem] {
        lock.lock()
        defer { lock.unlock() }

        var result: [TaskItem] = []
        result.reserveCapacity(observed.count)

        for item in observed {
            let key = item.uniqueKey
            switch item.rawStatus {
            case .needsInput(let reason, let stamp):
                let dismissedAt = state.dismissedRedStamps[key]
                if dismissedAt == nil || stamp > dismissedAt! + 1.0 {
                    previouslyActiveKeys.insert(key)
                    result.append(TaskItem(
                        uniqueKey: key,
                        app: item.app,
                        conversationId: item.conversationId,
                        title: item.title,
                        subtitle: reason.isEmpty ? item.subtitle : reason,
                        state: .red,
                        stateTimestamp: stamp,
                        updatedAt: item.updatedAt,
                        projectName: item.projectName,
                        preview: item.preview,
                        currentTool: item.currentTool
                    ))
                }

            case .running:
                previouslyActiveKeys.insert(key)
                result.append(TaskItem(
                    uniqueKey: key,
                    app: item.app,
                    conversationId: item.conversationId,
                    title: item.title,
                    subtitle: item.subtitle.isEmpty ? "正在运行中" : item.subtitle,
                    state: .yellow,
                    stateTimestamp: item.updatedAt.timeIntervalSince1970,
                    updatedAt: item.updatedAt,
                    projectName: item.projectName,
                    preview: item.preview,
                    currentTool: item.currentTool
                ))

            case .completed(let stamp):
                let isPostBaseline = stamp > state.baselineTimestamp
                let wasActiveInSession = previouslyActiveKeys.contains(key)
                let acknowledgedAt = state.acknowledgedCompletedStamps[key]
                let notYetAcknowledged = (acknowledgedAt == nil) || (stamp > acknowledgedAt! + 1.0)

                if (wasActiveInSession || isPostBaseline) && notYetAcknowledged {
                    result.append(TaskItem(
                        uniqueKey: key,
                        app: item.app,
                        conversationId: item.conversationId,
                        title: item.title,
                        subtitle: item.subtitle.isEmpty ? "已完成，待查看" : item.subtitle,
                        state: .green,
                        stateTimestamp: stamp,
                        updatedAt: item.updatedAt,
                        projectName: item.projectName,
                        preview: item.preview,
                        currentTool: item.currentTool
                    ))
                }

            case .idle:
                break
            }
        }

        result.sort { lhs, rhs in
            if lhs.state.priority != rhs.state.priority {
                return lhs.state.priority < rhs.state.priority
            }
            return lhs.updatedAt > rhs.updatedAt
        }
        return result
    }

    func markRead(task: TaskItem, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }

        let ackStamp = max(task.stateTimestamp, now.timeIntervalSince1970)
        switch task.state {
        case .green:
            state.acknowledgedCompletedStamps[task.uniqueKey] = ackStamp
            previouslyActiveKeys.remove(task.uniqueKey)
        case .red:
            state.dismissedRedStamps[task.uniqueKey] = ackStamp
        case .yellow:
            return
        }
        pruneOldStampsLocked(now: now)
        saveLocked()
    }

    func markAllGreenRead(currentTasks: [TaskItem], now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }

        var changed = false
        for task in currentTasks where task.state == .green {
            let ackStamp = max(task.stateTimestamp, now.timeIntervalSince1970)
            state.acknowledgedCompletedStamps[task.uniqueKey] = ackStamp
            previouslyActiveKeys.remove(task.uniqueKey)
            changed = true
        }
        if changed {
            pruneOldStampsLocked(now: now)
            saveLocked()
        }
    }

    private func pruneOldStampsLocked(now: Date) {
        let cutoff = now.timeIntervalSince1970 - 30 * 24 * 3600
        state.baselineTimestamp = max(state.baselineTimestamp, cutoff)
        state.acknowledgedCompletedStamps = state.acknowledgedCompletedStamps.filter { $0.value > cutoff }
        state.dismissedRedStamps = state.dismissedRedStamps.filter { $0.value > cutoff }
    }

    private func saveLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}

final class CodexMonitor: @unchecked Sendable {
    let baseDirectory: URL
    private let sqliteReader: SQLiteReader
    private let tailReader: TailFileReader
    private let cacheLock = NSLock()
    private var lastSuccessfulResults: [ObservedConversation] = []
    private var lastSuccessfulAt: Date?
    private let cacheTTL: TimeInterval = 30.0

    init(
        baseDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true),
        sqliteReader: SQLiteReader = SQLiteReader(),
        tailReader: TailFileReader = TailFileReader()
    ) {
        self.baseDirectory = baseDirectory
        self.sqliteReader = sqliteReader
        self.tailReader = tailReader
    }

    func poll(now: Date = Date()) -> [ObservedConversation] {
        guard let dbPath = resolveStateDatabasePath() else {
            return []
        }

        let sql = """
        SELECT id,
               coalesce(nullif(name,''), nullif(title,''), preview, first_user_message) AS display_title,
               rollout_path,
               updated_at,
               updated_at_ms,
               cwd
        FROM threads
        WHERE archived = 0
          AND (attached_thread_parent_id IS NULL OR attached_thread_parent_id = '')
          AND (thread_source IS NULL OR thread_source != 'subagent')
          AND source NOT LIKE '{"subagent"%'
        ORDER BY updated_at DESC
        LIMIT 35
        """
        guard let rows = sqliteReader.queryOptional(databasePath: dbPath, sql: sql) else {
            cacheLock.lock()
            let isFresh = lastSuccessfulAt.map { now.timeIntervalSince($0) <= cacheTTL } ?? false
            let cached = isFresh ? lastSuccessfulResults : []
            cacheLock.unlock()
            return cached
        }
        var results: [ObservedConversation] = []
        results.reserveCapacity(rows.count)

        for (index, row) in rows.enumerated() {
            guard let id = row["id"]?.stringValue, !id.isEmpty else { continue }
            let rawTitle = row["display_title"]?.stringValue
            let title = DateParsing.cleanTitle(rawTitle, fallback: "Codex 对话")
            let updatedSeconds: TimeInterval
            if let ms = row["updated_at_ms"]?.doubleValue, ms > 0 {
                updatedSeconds = ms / 1000.0
            } else if let sec = row["updated_at"]?.doubleValue, sec > 0 {
                updatedSeconds = sec
            } else {
                updatedSeconds = now.timeIntervalSince1970
            }
            let updatedAt = Date(timeIntervalSince1970: updatedSeconds)
            let cwd = row["cwd"]?.stringValue
            let projectName = cwd.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).lastPathComponent }

            let rolloutPath = row["rollout_path"]?.stringValue ?? ""
            let isRecent = index < 20 || now.timeIntervalSince(updatedAt) < 24 * 3600

            var rawStatus: RawConversationStatus = .idle(stamp: updatedSeconds)
            var subtitle = ""
            var preview = ""
            var currentTool = ""

            if isRecent, !rolloutPath.isEmpty {
                let (lines, fileMtime) = tailReader.readTailLinesUntilMatch(
                    atPath: rolloutPath,
                    initialBytes: 65_536,
                    maxBytes: 16_777_216,
                    matchAnyOf: ["\"task_started\"", "\"task_complete\"", "\"turn_aborted\""]
                )
                let parsed = Self.parseRolloutTail(
                    lines: lines,
                    fileMtime: fileMtime ?? updatedSeconds,
                    now: now,
                    fallbackUpdatedAt: updatedSeconds
                )
                rawStatus = parsed.status
                subtitle = parsed.subtitle
                preview = parsed.preview
                currentTool = parsed.currentTool
            }

            results.append(ObservedConversation(
                app: .codex,
                conversationId: id,
                title: title,
                subtitle: subtitle,
                rawStatus: rawStatus,
                updatedAt: updatedAt,
                projectName: projectName,
                preview: preview,
                currentTool: currentTool
            ))
        }

        cacheLock.lock()
        lastSuccessfulResults = results
        lastSuccessfulAt = now
        cacheLock.unlock()
        return results
    }

    private func resolveStateDatabasePath() -> String? {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: baseDirectory.path) else {
            return nil
        }
        let candidates = items.filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
        guard !candidates.isEmpty else {
            let fallback = baseDirectory.appendingPathComponent("state_5.sqlite").path
            return FileManager.default.fileExists(atPath: fallback) ? fallback : nil
        }
        let sorted = candidates.sorted { a, b in
            let numA = Int(a.replacingOccurrences(of: "state_", with: "").replacingOccurrences(of: ".sqlite", with: "")) ?? 0
            let numB = Int(b.replacingOccurrences(of: "state_", with: "").replacingOccurrences(of: ".sqlite", with: "")) ?? 0
            return numA > numB
        }
        return baseDirectory.appendingPathComponent(sorted[0]).path
    }

    static func parseRolloutTail(
        lines: [String],
        fileMtime: TimeInterval,
        now: Date = Date(),
        fallbackUpdatedAt: TimeInterval
    ) -> (status: RawConversationStatus, subtitle: String, preview: String, currentTool: String) {
        var lastTaskStartedIdx: Int?
        var lastTaskCompleteIdx: Int?
        var lastTaskCompleteTs: TimeInterval?
        var lastTurnAbortedIdx: Int?
        var lastApprovalEventIdx: Int?
        var lastApprovalReason: String?
        var lastApprovalTs: TimeInterval?
        var lastActiveWorkIdx: Int?

        var lastAssistantPreview = ""
        var lastToolCall: (idx: Int, name: String)?
        var openUserInputCalls: [String: (idx: Int, reason: String, ts: TimeInterval)] = [:]
        var pendingAsyncUserInputs: [String: (idx: Int, reason: String, ts: TimeInterval)] = [:]

        for (idx, line) in lines.enumerated() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let topType = (obj["type"] as? String) ?? ""
            let ts = DateParsing.parse(obj["timestamp"] as? String)?.timeIntervalSince1970 ?? fileMtime
            let payload = obj["payload"] as? [String: Any]
            let payloadType = (payload?["type"] as? String) ?? ""

            if topType == "event_msg" {
                let lowerType = payloadType.lowercased()
                if payloadType == "task_started" {
                    lastTaskStartedIdx = idx
                } else if payloadType == "task_complete" {
                    lastTaskCompleteIdx = idx
                    lastTaskCompleteTs = ts
                    openUserInputCalls.removeAll()
                    pendingAsyncUserInputs.removeAll()
                    lastApprovalEventIdx = nil
                } else if payloadType == "turn_aborted" {
                    lastTurnAbortedIdx = idx
                    openUserInputCalls.removeAll()
                    pendingAsyncUserInputs.removeAll()
                    lastApprovalEventIdx = nil
                } else if payloadType == "user_message" || payloadType == "user_input_response" {
                    openUserInputCalls.removeAll()
                    pendingAsyncUserInputs.removeAll()
                    lastApprovalEventIdx = nil
                } else if payloadType == "agent_message" {
                    if let msg = payload?["message"] as? String, !msg.isEmpty {
                        let cleaned = msg.components(separatedBy: .whitespacesAndNewlines)
                            .filter { !$0.isEmpty }.joined(separator: " ")
                        if !cleaned.isEmpty { lastAssistantPreview = cleaned }
                    }
                } else if lowerType.contains("approval") || lowerType.contains("elicitation") || lowerType.contains("user_input_request") || lowerType.contains("plan_approval") {
                    lastApprovalEventIdx = idx
                    lastApprovalReason = "等待你审批确认"
                    lastApprovalTs = ts
                }
            } else if topType == "response_item", let payload {
                if payloadType == "function_call" || payloadType == "custom_tool_call" {
                    lastActiveWorkIdx = idx
                    let name = (payload["name"] as? String) ?? ""
                    if !name.isEmpty { lastToolCall = (idx: idx, name: name) }
                    let callId = (payload["call_id"] as? String) ?? "idx_\(idx)"
                    if name == "request_user_input_async" {
                        pendingAsyncUserInputs[callId] = (idx: idx, reason: "等待你选择/输入", ts: ts)
                    } else if ["request_user_input", "ask_user_question", "request_permissions"].contains(name) {
                        let reason = (name == "request_permissions") ? "等待你审批确认" : "等待你选择/输入"
                        openUserInputCalls[callId] = (idx: idx, reason: reason, ts: ts)
                    }
                } else if payloadType == "function_call_output" || payloadType == "custom_tool_call_output" {
                    lastActiveWorkIdx = idx
                    if let callId = payload["call_id"] as? String {
                        openUserInputCalls.removeValue(forKey: callId)
                        if pendingAsyncUserInputs[callId] != nil && !Self.isAcceptedAsyncAck(payload["output"]) {
                            pendingAsyncUserInputs.removeValue(forKey: callId)
                        }
                    }
                } else if payloadType == "reasoning" {
                    lastActiveWorkIdx = idx
                } else if payloadType == "message" {
                    let role = payload["role"] as? String
                    let phase = payload["phase"] as? String
                    if role == "user" {
                        openUserInputCalls.removeAll()
                        pendingAsyncUserInputs.removeAll()
                        lastApprovalEventIdx = nil
                    } else if phase == "commentary" {
                        lastActiveWorkIdx = idx
                    }
                    if role == "assistant",
                       let content = payload["content"] as? [[String: Any]] {
                        let text = content.compactMap { $0["text"] as? String }
                            .joined(separator: " ")
                        let cleaned = text.components(separatedBy: .whitespacesAndNewlines)
                            .filter { !$0.isEmpty }.joined(separator: " ")
                        if !cleaned.isEmpty { lastAssistantPreview = cleaned }
                    }
                }
            }
        }

        // 1. Check unresolved user input call (sync or async) or trailing approval request
        let allPendingInputs = Array(openUserInputCalls.values) + Array(pendingAsyncUserInputs.values)
        if let pendingCall = allPendingInputs.max(by: { $0.idx < $1.idx }) {
            let maxEndIdx = max(lastTaskCompleteIdx ?? -1, lastTurnAbortedIdx ?? -1)
            if pendingCall.idx > maxEndIdx {
                return (.needsInput(reason: pendingCall.reason, stamp: pendingCall.ts), pendingCall.reason, lastAssistantPreview, "等你回答")
            }
        }

        if let approvalIdx = lastApprovalEventIdx {
            let maxEndIdx = max(lastTaskCompleteIdx ?? -1, lastTurnAbortedIdx ?? -1)
            if approvalIdx > maxEndIdx {
                let reason = lastApprovalReason ?? "等待你审批确认"
                return (.needsInput(reason: reason, stamp: lastApprovalTs ?? fileMtime), reason, lastAssistantPreview, "")
            }
        }

        // 2. Active turn or active work occurring after last completion
        let startIdx = lastTaskStartedIdx ?? -1
        let completeIdx = lastTaskCompleteIdx ?? -1
        let abortIdx = lastTurnAbortedIdx ?? -1
        let activeWorkIdx = lastActiveWorkIdx ?? -1
        let recentlyModified = now.timeIntervalSince1970 - fileMtime <= 2 * 3600

        if (startIdx > completeIdx && startIdx > abortIdx) || (activeWorkIdx > completeIdx && activeWorkIdx > abortIdx) {
            if recentlyModified {
                var toolLabel = ""
                if let tool = lastToolCall,
                   tool.idx > completeIdx && tool.idx > abortIdx {
                    toolLabel = currentToolLabel(app: .codex, toolName: tool.name)
                }
                return (.running, "正在执行任务", lastAssistantPreview, toolLabel)
            } else {
                return (.idle(stamp: fallbackUpdatedAt), "", lastAssistantPreview, "")
            }
        }

        // 3. Completed only when task_complete is the final terminal event and settled >= 3s
        if completeIdx >= 0 && completeIdx > abortIdx {
            let stamp = lastTaskCompleteTs ?? fileMtime
            if now.timeIntervalSince1970 - stamp < 3.0 {
                return (.running, "正在收尾", lastAssistantPreview, "")
            }
            return (.completed(stamp: stamp), "已完成，待查看", lastAssistantPreview, "")
        }

        return (.idle(stamp: fallbackUpdatedAt), "", lastAssistantPreview, "")
    }

    private static func isAcceptedAsyncAck(_ output: Any?) -> Bool {
        if let str = output as? String {
            let compact = str.replacingOccurrences(of: " ", with: "").lowercased()
            return compact.contains("\"accepted\":true")
        }
        if let dict = output as? [String: Any], let accepted = dict["accepted"] as? Bool {
            return accepted
        }
        return false
    }
}

final class AntigravityMonitor: @unchecked Sendable {
    let baseDirectory: URL
    private let sqliteReader: SQLiteReader
    private let tailReader: TailFileReader
    private let cacheLock = NSLock()
    private var lastSuccessfulResults: [ObservedConversation] = []
    private var lastSuccessfulAt: Date?
    private var lastSubagentWaitingByRoot: [String: (reason: String, stamp: TimeInterval)] = [:]
    private var lastSubagentQueryAt: Date?
    private let cacheTTL: TimeInterval = 30.0

    init(
        baseDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity", isDirectory: true),
        sqliteReader: SQLiteReader = SQLiteReader(),
        tailReader: TailFileReader = TailFileReader()
    ) {
        self.baseDirectory = baseDirectory
        self.sqliteReader = sqliteReader
        self.tailReader = tailReader
    }

    func poll(now: Date = Date()) -> [ObservedConversation] {
        let dbPath = baseDirectory.appendingPathComponent("conversation_summaries.db").path
        let sql = """
        SELECT conversation_id, title, preview, status, not_fully_idle, killed,
               last_modified_time, last_user_input_time, parent_conversation_id, step_count,
               raw_summary
        FROM conversation_summaries
        WHERE killed = 0 AND (parent_conversation_id IS NULL OR parent_conversation_id = '')
        ORDER BY last_modified_time DESC
        LIMIT 40
        """
        guard let rows = sqliteReader.queryOptional(databasePath: dbPath, sql: sql) else {
            cacheLock.lock()
            let isFresh = lastSuccessfulAt.map { now.timeIntervalSince($0) <= cacheTTL } ?? false
            let cached = isFresh ? lastSuccessfulResults : []
            cacheLock.unlock()
            return cached
        }

        let subagentSQL = """
        SELECT conversation_id, parent_conversation_id, last_modified_time, raw_summary
        FROM conversation_summaries
        WHERE killed = 0
          AND parent_conversation_id IS NOT NULL
          AND parent_conversation_id != ''
          AND (status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_BUSY') OR not_fully_idle != 0)
        ORDER BY last_modified_time DESC
        LIMIT 50
        """
        var subagentWaitingByRoot: [String: (reason: String, stamp: TimeInterval)] = [:]
        if let subagentRows = sqliteReader.queryOptional(databasePath: dbPath, sql: subagentSQL) {
            var parentByChild: [String: String] = [:]
            parentByChild.reserveCapacity(subagentRows.count)
            for subRow in subagentRows {
                if let childId = subRow["conversation_id"]?.stringValue, !childId.isEmpty,
                   let parentId = subRow["parent_conversation_id"]?.stringValue, !parentId.isEmpty {
                    parentByChild[childId] = parentId
                }
            }

            for subRow in subagentRows {
                guard let parentId = subRow["parent_conversation_id"]?.stringValue, !parentId.isEmpty,
                      let reason = Self.waitingReasonFromRawSummary(subRow["raw_summary"]?.dataValue) else {
                    continue
                }
                var rootId = parentId
                for _ in 0..<8 {
                    if let nextParent = parentByChild[rootId], !nextParent.isEmpty, nextParent != rootId {
                        rootId = nextParent
                    } else {
                        break
                    }
                }
                let subStamp = (DateParsing.parse(subRow["last_modified_time"]?.stringValue) ?? now).timeIntervalSince1970
                if let existing = subagentWaitingByRoot[rootId] {
                    if subStamp > existing.stamp {
                        subagentWaitingByRoot[rootId] = (reason, subStamp)
                    }
                } else {
                    subagentWaitingByRoot[rootId] = (reason, subStamp)
                }
            }
            cacheLock.lock()
            lastSubagentWaitingByRoot = subagentWaitingByRoot
            lastSubagentQueryAt = now
            cacheLock.unlock()
        } else {
            cacheLock.lock()
            let isSubFresh = lastSubagentQueryAt.map { now.timeIntervalSince($0) <= cacheTTL } ?? false
            if isSubFresh {
                subagentWaitingByRoot = lastSubagentWaitingByRoot
            }
            cacheLock.unlock()
        }

        var results: [ObservedConversation] = []
        results.reserveCapacity(rows.count)

        for row in rows {
            guard let conversationId = row["conversation_id"]?.stringValue, !conversationId.isEmpty else {
                continue
            }
            let rawTitle = row["title"]?.stringValue
            let rawPreview = row["preview"]?.stringValue
            let title = DateParsing.cleanTitle(
                (rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? rawTitle : rawPreview,
                fallback: "Antigravity 对话"
            )
            let dbStatus = row["status"]?.stringValue ?? ""
            let notFullyIdle = (row["not_fully_idle"]?.int64Value ?? 0) != 0
            let modifiedDate = DateParsing.parse(row["last_modified_time"]?.stringValue) ?? now
            let age = now.timeIntervalSince(modifiedDate)

            let isActiveInDB = (dbStatus == "CASCADE_RUN_STATUS_RUNNING" || dbStatus == "CASCADE_RUN_STATUS_BUSY" || notFullyIdle)
            var resolvedStatus: RawConversationStatus
            var subtitle: String
            var currentTool = ""

            if let directWaitingReason = Self.waitingReasonFromRawSummary(row["raw_summary"]?.dataValue) {
                resolvedStatus = .needsInput(reason: directWaitingReason, stamp: modifiedDate.timeIntervalSince1970)
                subtitle = directWaitingReason
            } else if let subWaiting = subagentWaitingByRoot[conversationId] {
                resolvedStatus = .needsInput(
                    reason: subWaiting.reason,
                    stamp: max(modifiedDate.timeIntervalSince1970, subWaiting.stamp)
                )
                subtitle = subWaiting.reason
            } else if isActiveInDB || age <= 1800 {
                let transcriptPath = baseDirectory
                    .appendingPathComponent("brain", isDirectory: true)
                    .appendingPathComponent(conversationId, isDirectory: true)
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    .path
                let (lines, fileMtime) = tailReader.readTailLines(atPath: transcriptPath)
                let transcriptState = Self.detectActiveOrWaitingInTranscript(lines: lines, fileMtime: fileMtime, now: now)

                switch transcriptState {
                case .needsInput(let reason):
                    resolvedStatus = .needsInput(reason: reason, stamp: modifiedDate.timeIntervalSince1970)
                    subtitle = reason
                case .running(let toolName):
                    resolvedStatus = .running
                    subtitle = "正在思考与执行"
                    currentTool = currentToolLabel(app: .antigravity, toolName: toolName)
                case .none:
                    if isActiveInDB {
                        resolvedStatus = .running
                        subtitle = "正在思考与执行"
                        currentTool = currentToolLabel(
                            app: .antigravity,
                            toolName: Self.lastToolNameInTranscript(lines: lines))
                    } else if age < 3.0 {
                        resolvedStatus = .running
                        subtitle = "正在收尾"
                    } else {
                        resolvedStatus = .completed(stamp: modifiedDate.timeIntervalSince1970)
                        subtitle = "已完成，待查看"
                    }
                }
            } else if dbStatus == "CASCADE_RUN_STATUS_IDLE" {
                resolvedStatus = .completed(stamp: modifiedDate.timeIntervalSince1970)
                subtitle = "已完成，待查看"
            } else {
                resolvedStatus = .idle(stamp: modifiedDate.timeIntervalSince1970)
                subtitle = ""
            }

            results.append(ObservedConversation(
                app: .antigravity,
                conversationId: conversationId,
                title: title,
                subtitle: subtitle,
                rawStatus: resolvedStatus,
                updatedAt: modifiedDate,
                preview: DateParsing.cleanTitle(rawPreview, fallback: "", maxLength: 120),
                currentTool: currentTool
            ))
        }

        cacheLock.lock()
        lastSuccessfulResults = results
        lastSuccessfulAt = now
        cacheLock.unlock()
        return results
    }

    enum TranscriptState: Equatable {
        case needsInput(reason: String)
        case running(toolName: String)
        case none
    }

    /// Last PLANNER_RESPONSE tool name in the transcript tail, if any.
    static func lastToolNameInTranscript(lines: [String]) -> String {
        for line in lines.suffix(12).reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "PLANNER_RESPONSE",
                  let toolCalls = obj["tool_calls"] as? [[String: Any]],
                  let name = toolCalls.last?["name"] as? String,
                  !name.isEmpty else { continue }
            return name
        }
        return ""
    }

    static func detectWaitingInTranscript(lines: [String]) -> String? {
        if case .needsInput(let reason) = detectActiveOrWaitingInTranscript(lines: lines, fileMtime: nil, now: Date()) {
            return reason
        }
        return nil
    }

    static func detectActiveOrWaitingInTranscript(
        lines: [String],
        fileMtime: TimeInterval? = nil,
        now: Date = Date()
    ) -> TranscriptState {
        guard !lines.isEmpty else { return .none }
        var parsedEntries: [[String: Any]] = []
        parsedEntries.reserveCapacity(min(lines.count, 12))

        for line in lines.suffix(12) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            parsedEntries.append(obj)
        }
        guard let last = parsedEntries.last else { return .none }

        let lastStatus = ((last["status"] as? String) ?? "").uppercased()
        if lastStatus.contains("WAITING") || lastStatus.contains("APPROVAL") {
            return .needsInput(reason: "等待你审批确认")
        }

        let lastType = (last["type"] as? String) ?? ""
        if lastType == "PLANNER_RESPONSE", let toolCalls = last["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
            for call in toolCalls {
                let name = (call["name"] as? String) ?? ""
                if name == "ask_question" {
                    return .needsInput(reason: "等待你选择/回答")
                }
                if Self.toolCallRequestsUserFeedback(call) {
                    return .needsInput(reason: "等待你确认计划")
                }
            }
            // Pending non-question tool calls mean the turn is still executing
            let freshFile = fileMtime.map { now.timeIntervalSince1970 - $0 <= 1800 } ?? true
            if freshFile {
                return .running(toolName: (toolCalls.last?["name"] as? String) ?? "")
            }
        }

        // If the last step is a tool-output GENERIC step right after a PLANNER_RESPONSE
        // that requested plan/user feedback (RequestFeedback/BlockedOnUser) with no USER_INPUT after it
        if lastType == "GENERIC", parsedEntries.count >= 2 {
            let prev = parsedEntries[parsedEntries.count - 2]
            if (prev["type"] as? String) == "PLANNER_RESPONSE",
               let toolCalls = prev["tool_calls"] as? [[String: Any]] {
                for call in toolCalls where Self.toolCallRequestsUserFeedback(call) {
                    return .needsInput(reason: "等待你确认计划")
                }
            }
        }

        if lastStatus == "RUNNING" {
            let freshFile = fileMtime.map { now.timeIntervalSince1970 - $0 <= 1800 } ?? true
            if freshFile {
                return .running(toolName: lastToolNameInTranscript(lines: lines))
            }
        }

        return .none
    }

    private static func toolCallRequestsUserFeedback(_ call: [String: Any]) -> Bool {
        let name = (call["name"] as? String) ?? ""
        guard ["write_file", "edit_file", "notify_user"].contains(name) else {
            return false
        }
        if let args = extractToolArgs(call) {
            if let req = args["RequestFeedback"] as? Bool, req { return true }
            if let blocked = args["BlockedOnUser"] as? Bool, blocked { return true }
            if let meta = args["ArtifactMetadata"] as? [String: Any],
               let req = meta["RequestFeedback"] as? Bool, req {
                return true
            }
        }
        return false
    }

    private static func extractToolArgs(_ call: [String: Any]) -> [String: Any]? {
        for key in ["arguments", "input", "args"] {
            if let dict = call[key] as? [String: Any] {
                return dict
            }
            if let str = call[key] as? String,
               let data = str.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return dict
            }
        }
        return nil
    }

    /// Extracts raw payloads for `CascadeTrajectorySummary.waiting_steps` (protobuf field 8, wire type 2).
    static func extractWaitingStepPayloads(from rawSummary: Data) -> [Data] {
        var payloads: [Data] = []
        var offset = 0
        let count = rawSummary.count

        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while offset < count {
                let byte = rawSummary[offset]
                offset += 1
                if shift >= 64 { return nil }
                value |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return value
                }
                shift += 7
            }
            return nil
        }

        while offset < count {
            guard let tag = readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            guard fieldNumber > 0 else { break }

            switch wireType {
            case 0: // Varint
                guard readVarint() != nil else { return payloads }
            case 1: // 64-bit
                guard offset + 8 <= count else { return payloads }
                offset += 8
            case 2: // Length-delimited
                guard let lenU64 = readVarint(),
                      lenU64 <= UInt64(count - offset) else {
                    return payloads
                }
                let length = Int(lenU64)
                let slice = rawSummary.subdata(in: offset..<(offset + length))
                offset += length
                if fieldNumber == 8 && !slice.isEmpty {
                    payloads.append(slice)
                }
            case 5: // 32-bit
                guard offset + 4 <= count else { return payloads }
                offset += 4
            default:
                return payloads
            }
        }
        return payloads
    }

    /// Returns a localized waiting reason when `raw_summary` contains pending `waiting_steps` (field 8).
    static func waitingReasonFromRawSummary(_ rawSummary: Data?) -> String? {
        guard let rawSummary, !rawSummary.isEmpty else { return nil }
        let payloads = extractWaitingStepPayloads(from: rawSummary)
        guard !payloads.isEmpty else { return nil }

        let combined = payloads
            .compactMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .ascii) }
            .joined(separator: " ")
            .lowercased()

        if combined.contains("webview_browser") || combined.contains("browser_") {
            return "等待你审批浏览器操作"
        }
        if combined.contains("run_command") {
            return "等待你审批命令执行"
        }
        if combined.contains("ask_question") {
            return "等待你选择/回答"
        }
        if combined.contains("write_file") || combined.contains("edit_file") || combined.contains("replace_file") {
            return "等待你审批文件修改"
        }
        return "等待你审批操作"
    }
}

// MARK: - Muse adapter (self-report file; Muse has no local state store)

/// Parses ~/.ai-status-probe/muse-events.jsonl. Each line is a metadata-only
/// self-report written by Muse: ts (ISO8601 +08:00), source "muse", event
/// (UserPromptSubmit / PermissionRequest / PreToolUse with
/// tool=request_user_input / Stop / Interrupt / SessionEnd), session (chat
/// UUID), cwd (short task label). Only the last 2 hours are considered.
final class MuseMonitor: @unchecked Sendable {
    let eventsPath: String
    private let tailReader: TailFileReader

    init(eventsPath: String = NSHomeDirectory() + "/.ai-status-probe/muse-events.jsonl",
         tailReader: TailFileReader = TailFileReader()) {
        self.eventsPath = eventsPath
        self.tailReader = tailReader
    }

    func poll(now: Date = Date()) -> [ObservedConversation] {
        let (lines, _) = tailReader.readTailLines(atPath: eventsPath, maxBytes: 262_144)
        let cutoff = now.addingTimeInterval(-2 * 3600)

        struct Accum {
            var title: String = "Muse 任务"
            var status: RawConversationStatus = .idle(stamp: 0)
            var updatedAt: Date = .distantPast
            var ended: Bool = false
        }
        var bySession: [String: Accum] = [:]
        var order: [String] = []

        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["source"] as? String) == "muse",
                  let event = obj["event"] as? String,
                  let ts = DateParsing.parse(obj["ts"] as? String),
                  ts >= cutoff else { continue }
            let session = (obj["session"] as? String) ?? ""
            guard !session.isEmpty else { continue }
            if bySession[session] == nil { order.append(session) }
            var acc = bySession[session] ?? Accum()
            if let label = obj["cwd"] as? String, !label.isEmpty {
                acc.title = label
            }
            acc.updatedAt = max(acc.updatedAt, ts)
            let stamp = ts.timeIntervalSince1970
            switch event {
            case "UserPromptSubmit":
                acc.status = .running
                acc.ended = false
            case "PermissionRequest":
                acc.status = .needsInput(reason: "等待你审批确认", stamp: stamp)
            case "PreToolUse":
                if ((obj["tool"] as? String) ?? "").contains("request_user_input") {
                    acc.status = .needsInput(reason: "等待你选择/回答", stamp: stamp)
                }
            case "Stop":
                // Keep a pending question visible (async request_user_input
                // is not cleared by Stop in v1 semantics).
                if case .needsInput = acc.status {
                    // stay red
                } else {
                    acc.status = .completed(stamp: stamp)
                }
            case "Interrupt":
                acc.status = .idle(stamp: stamp)
            case "SessionEnd":
                acc.ended = true
            default:
                break
            }
            bySession[session] = acc
        }

        return order.compactMap { session in
            guard let acc = bySession[session], !acc.ended else { return nil }
            // A running report older than 30 min with no Stop is stale
            // (missed self-report); do not pin the row forever.
            if case .running = acc.status, now.timeIntervalSince(acc.updatedAt) > 1800 {
                return nil
            }
            if case .needsInput = acc.status, now.timeIntervalSince(acc.updatedAt) > 1800 {
                return nil
            }
            return ObservedConversation(
                app: .muse,
                conversationId: session,
                title: DateParsing.cleanTitle(acc.title, fallback: "Muse 任务"),
                subtitle: "",
                rawStatus: acc.status,
                updatedAt: acc.updatedAt
            )
        }
    }
}

// MARK: - Views (from v1)

func elapsedText(_ seconds: TimeInterval) -> String {
    // Minute granularity: second-level ticking is visual noise.
    let total = max(0, Int(seconds))
    if total < 60 { return "刚刚" }
    if total < 3600 { return "\(total / 60)分钟" }
    let h = total / 3600, m = (total % 3600) / 60
    return m == 0 ? "\(h)小时" : "\(h)小时\(m)分"
}

/// Container that drags the window by its background and serves the context menu.
class DragView: NSView {
    var onRightClick: ((NSEvent) -> Void)?
    var onMoved: (() -> Void)?
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero
    private(set) var dragDistance: CGFloat = 0

    override func mouseDown(with event: NSEvent) {
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window?.frame.origin ?? .zero
        dragDistance = 0
    }

    override func mouseDragged(with event: NSEvent) {
        guard let win = window else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - dragStartMouse.x
        let dy = now.y - dragStartMouse.y
        dragDistance = max(dragDistance, hypot(dx, dy))
        win.setFrameOrigin(NSPoint(x: dragStartOrigin.x + dx,
                                   y: dragStartOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        if dragDistance >= 4 { onMoved?() }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }
}

final class RowView: DragView {
    var onClick: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking { removeTrackingArea(old) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    func applyCardStyle() {
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.backgroundColor =
            NSColor(calibratedWhite: 0, alpha: 0.035).cgColor
    }

    override func mouseEntered(with event: NSEvent) {
        wantsLayer = true
        layer?.cornerRadius = 11
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.15)
        layer?.backgroundColor =
            NSColor(calibratedWhite: 0, alpha: 0.075).cgColor
        CATransaction.commit()
    }

    override func mouseExited(with event: NSEvent) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.2)
        layer?.backgroundColor =
            NSColor(calibratedWhite: 0, alpha: 0.035).cgColor
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if dragDistance < 4 { onClick?() }
    }
}

final class ContainerView: DragView {
    var onHoverEnter: (() -> Void)?
    var onHoverExit: (() -> Void)?
    private var hoverTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = hoverTracking { removeTrackingArea(old) }
        // .inVisibleRect keeps the area glued to the panel across resizes,
        // so rebuildUI recreating subviews never drops hover events.
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways,
                                            .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverEnter?()
    }

    override func mouseExited(with event: NSEvent) {
        onHoverExit?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for sub in subviews {
            if (sub is NSButton || sub is RowView) && sub.frame.contains(local) {
                return sub
            }
        }
        return bounds.contains(local) ? self : nil
    }
}

func makeLabel(_ text: String, size: CGFloat, color: NSColor,
               bold: Bool = false) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = bold ? NSFont.systemFont(ofSize: size, weight: .semibold)
                      : NSFont.systemFont(ofSize: size)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.isSelectable = false
    return label
}


// MARK: - Settings (UserDefaults, applied live)

/// All user-tunable options. Defaults match pre-settings behavior.
/// Existing keys (compact/muted/hoverExpand/collapsed) are kept for
/// compatibility with earlier builds.
struct Settings {
    var showCodex: Bool
    var showAntigravity: Bool
    var showMuse: Bool
    var maxRows: Int            // 2...8, default 4
    var windowWidth: CGFloat    // 260 / 300 / 340, default 300
    var compact: Bool
    var hoverExpand: Bool
    var muted: Bool
    var soundRed: Bool          // 等你处理提示音
    var soundGreen: Bool        // 完成提示音
    var showPreview: Bool
    var showCurrentTool: Bool
    var pollInterval: TimeInterval  // 1 / 1.5 / 3 / 5, default 1.5
    var greenRetentionMinutes: Int  // 30 / 120 / 0 = 不过期, default 120
    var iconSize: CGFloat       // 28 / 34 / 40, default 34

    static var current: Settings {
        let d = UserDefaults.standard
        func bool(_ key: String, _ fallback: Bool) -> Bool {
            d.object(forKey: key) as? Bool ?? fallback
        }
        let rows = d.object(forKey: "maxRows") as? Int ?? 4
        let width = d.object(forKey: "windowWidth") as? Double ?? 300
        let poll = d.object(forKey: "pollInterval") as? Double ?? 1.5
        let icon = d.object(forKey: "iconSize") as? Double ?? 34
        return Settings(
            showCodex: bool("showCodex", true),
            showAntigravity: bool("showAntigravity", true),
            showMuse: bool("showMuse", true),
            maxRows: min(8, max(2, rows)),
            windowWidth: CGFloat([260.0, 300.0, 340.0].contains(width) ? width : 300),
            compact: bool("compact", false),
            hoverExpand: bool("hoverExpand", true),
            muted: bool("muted", false),
            soundRed: bool("soundRed", true),
            soundGreen: bool("soundGreen", true),
            showPreview: bool("showPreview", true),
            showCurrentTool: bool("showCurrentTool", true),
            pollInterval: [1.0, 1.5, 3.0, 5.0].contains(poll) ? poll : 1.5,
            greenRetentionMinutes: d.object(forKey: "greenRetentionMinutes") as? Int ?? 120,
            iconSize: CGFloat([28.0, 34.0, 40.0].contains(icon) ? icon : 34)
        )
    }

    func shows(_ app: AIApp) -> Bool {
        switch app {
        case .codex: return showCodex
        case .antigravity: return showAntigravity
        case .muse: return showMuse
        }
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NSPanel!
    private var container: ContainerView!

    private let stateStore = StateStore()
    private let codexMonitor = CodexMonitor()
    private let antigravityMonitor = AntigravityMonitor()
    private let museMonitor = MuseMonitor()
    private let pollQueue = DispatchQueue(label: "ai-status-v2.poll", qos: .utility)
    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var pollInFlight = false

    private var tasks: [TaskItem] = []
    private var previousStates: [String: TaskLightState] = [:]
    private var hasPolledOnce = false
    private var uiSignature: String = ""
    private var rowSubtitles: [(TaskItem, NSTextField)] = []

    private var settings = Settings.current
    private var collapsed: Bool = UserDefaults.standard.bool(forKey: "collapsed")
    /// Hover-to-expand (default ON). `collapsed` is the user's base state;
    /// hover only overrides display while the mouse is inside.
    private var hoverExpandEnabled: Bool { settings.hoverExpand }
    private var hoverExpanded = false
    private var pinnedOpen = false
    private var pendingCollapse: DispatchWorkItem?
    private var displayCollapsed: Bool { collapsed && !hoverExpanded }
    private var muted: Bool { settings.muted }
    private var compact: Bool { settings.compact }
    private var expandedWidth: CGFloat {
        compact ? settings.windowWidth - 36 : settings.windowWidth
    }
    private let collapsedWidth: CGFloat = 168
    private let headerHeight: CGFloat = 34
    private var rowHeight: CGFloat {
        if settings.showPreview { return compact ? 52 : 62 }
        return compact ? 38 : 46
    }
    private var maxRows: Int { settings.maxRows }
    private var settingsWindowController: SettingsWindowController?

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel()
        rebuildUI(force: true)
        restorePosition()
        panel.orderFrontRegardless()
        pollNow()
        restartPollTimer()
        // 1s tick only refreshes elapsed labels (minute granularity text).
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateElapsed(now: Date())
        }
    }

    private func buildPanel() {
        let rect = NSRect(x: 0, y: 0, width: expandedWidth, height: 80)
        panel = NSPanel(contentRect: rect,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = false
        panel.appearance = NSAppearance(named: .aqua)  // always light theme

        container = ContainerView(frame: rect)
        container.wantsLayer = true
        container.layer?.backgroundColor =
            NSColor(calibratedWhite: 0.99, alpha: 0.90).cgColor
        container.layer?.cornerRadius = 18
        container.layer?.borderWidth = 0.5
        container.layer?.borderColor =
            NSColor(calibratedWhite: 0, alpha: 0.07).cgColor
        container.layer?.shadowColor = NSColor.black.cgColor
        container.layer?.shadowOpacity = 0.16
        container.layer?.shadowRadius = 22
        container.layer?.shadowOffset = NSSize(width: 0, height: -6)
        container.autoresizingMask = [.width, .height]
        container.onRightClick = { [weak self] event in self?.showMenu(event) }
        container.onMoved = { [weak self] in self?.savePosition() }
        container.onHoverEnter = { [weak self] in self?.hoverEntered() }
        container.onHoverExit = { [weak self] in self?.hoverExited() }
        panel.contentView = container

        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: vf.maxX - expandedWidth - 16,
                                         y: vf.maxY - 96))
        }
    }

    private func restorePosition() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "windowX") != nil else { return }
        var origin = NSPoint(x: defaults.double(forKey: "windowX"),
                             y: defaults.double(forKey: "windowY"))
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            origin.x = min(max(origin.x, vf.minX),
                           max(vf.minX, vf.maxX - panel.frame.width))
            origin.y = min(max(origin.y, vf.minY),
                           max(vf.minY, vf.maxY - panel.frame.height))
        }
        panel.setFrameOrigin(origin)
    }

    private func savePosition() {
        let origin = panel.frame.origin
        UserDefaults.standard.set(Double(origin.x), forKey: "windowX")
        UserDefaults.standard.set(Double(origin.y), forKey: "windowY")
    }

    private func restartPollTimer() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: settings.pollInterval,
                                         repeats: true) { [weak self] _ in
            self?.pollNow()
        }
    }

    /// Reload settings from UserDefaults and apply without restart.
    func applySettings() {
        let oldInterval = settings.pollInterval
        settings = Settings.current
        if settings.pollInterval != oldInterval { restartPollTimer() }
        if !settings.hoverExpand {
            pendingCollapse?.cancel()
            pendingCollapse = nil
            hoverExpanded = false
        }
        rebuildUI(force: true)
        pollNow()
    }

    // MARK: Polling

    private func pollNow() {
        if pollInFlight { return }
        pollInFlight = true
        let codex = codexMonitor
        let antigravity = antigravityMonitor
        let muse = museMonitor
        let store = stateStore
        let currentSettings = settings
        pollQueue.async { [weak self] in
            let now = Date()
            let observed = (codex.poll(now: now)
                + antigravity.poll(now: now)
                + muse.poll(now: now))
                .filter { currentSettings.shows($0.app) }
            var reconciled = store.reconcile(observed: observed)
            if currentSettings.greenRetentionMinutes > 0 {
                let cutoff = now.timeIntervalSince1970
                    - Double(currentSettings.greenRetentionMinutes) * 60
                reconciled = reconciled.filter {
                    $0.state != .green || $0.stateTimestamp >= cutoff
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                self.applyTasks(reconciled)
            }
        }
    }

    private func applyTasks(_ newTasks: [TaskItem]) {
        if hasPolledOnce && !muted {
            for task in newTasks {
                let before = previousStates[task.uniqueKey]
                if before != task.state {
                    if task.state == .red && settings.soundRed { playSound("Ping") }
                    if task.state == .green && before == .yellow
                        && settings.soundGreen { playSound("Glass") }
                }
            }
        }
        hasPolledOnce = true
        previousStates = Dictionary(uniqueKeysWithValues: newTasks.map { ($0.uniqueKey, $0.state) })
        tasks = newTasks
        rebuildUI(force: false)
        updateElapsed(now: Date())
    }

    private func playSound(_ name: String) {
        if muted { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    // MARK: UI

    private func subtitleText(_ task: TaskItem, now: Date) -> String {
        var parts = [task.app.displayName]
        if let project = task.projectName, !project.isEmpty, project != task.title {
            parts.append(project)
        } else if task.state == .red, !task.subtitle.isEmpty {
            parts.append(task.subtitle)
        }
        if settings.showCurrentTool, task.state == .yellow, !task.currentTool.isEmpty {
            parts.append(task.currentTool)
        }
        let elapsed = elapsedText(now.timeIntervalSince(task.updatedAt))
        switch task.state {
        case .red:
            parts.append("已等待 \(elapsed)")
        case .yellow:
            parts.append(elapsed == "刚刚" ? "刚刚开始" : "已运行 \(elapsed)")
        case .green:
            parts.append(elapsed == "刚刚" ? "刚刚完成" : "\(elapsed)前完成")
        }
        return parts.joined(separator: " · ")
    }

    private func rebuildUI(force: Bool) {
        let now = Date()
        let signature = (displayCollapsed ? "C" : "E") + (muted ? "M" : "-")
            + (compact ? "K" : "-")
            + "|\(settings.maxRows)/\(Int(expandedWidth))/\(settings.showPreview)"
            + "/\(settings.showCurrentTool)/\(Int(settings.iconSize))|" + tasks.map {
                "\($0.uniqueKey):\($0.state.rawValue):\($0.title):\($0.preview):\($0.currentTool)"
            }.joined(separator: ",")
        if !force && signature == uiSignature { return }
        uiSignature = signature
        rowSubtitles = []
        for sub in container.subviews { sub.removeFromSuperview() }

        if displayCollapsed {
            buildCollapsed(now: now)
            return
        }

        let shown = Array(tasks.prefix(maxRows))
        let overflow = tasks.count - shown.count
        var rowCount = max(1, shown.count) + (overflow > 0 ? 1 : 0)
        rowCount = min(rowCount, maxRows + 1)
        let rowGap: CGFloat = 6
        let height = 10 + headerHeight + CGFloat(rowCount) * rowHeight
            + CGFloat(max(0, rowCount - 1)) * rowGap + 10
        resizePanel(width: expandedWidth, height: height)

        let headerY = height - 10 - headerHeight
        let title = makeLabel("AI 状态", size: 14,
                              color: NSColor(calibratedWhite: 0.12, alpha: 1),
                              bold: true)
        title.frame = NSRect(x: 16, y: headerY + 7, width: 62, height: 20)
        container.addSubview(title)

        let attention = tasks.filter { $0.state == .red }.count
        let unread = tasks.filter { $0.state == .green }.count
        let running = tasks.filter { $0.state == .yellow }.count
        let summary = makeLabel(
            attention > 0 ? "\(attention) 个等你处理"
                : (unread > 0 ? "\(unread) 个已完成未看"
                   : (running > 0 ? "\(running) 个运行中" : "全部正常")),
            size: 11,
            color: attention > 0 ? NSColor.systemOrange
                : (unread > 0 ? NSColor.systemGreen
                              : NSColor(calibratedWhite: 0.55, alpha: 1)),
            bold: attention > 0 || unread > 0)
        summary.frame = NSRect(x: 78, y: headerY + 8,
                               width: max(56, expandedWidth - 208), height: 18)
        container.addSubview(summary)

        if unread > 0 {
            let clearButton = FirstMouseButton(title: "清除", target: self,
                                       action: #selector(clearUnread))
            clearButton.isBordered = false
            clearButton.font = NSFont.systemFont(ofSize: 11)
            clearButton.contentTintColor = NSColor.systemGreen
            clearButton.frame = NSRect(x: expandedWidth - 126,
                                       y: headerY + 7, width: 42, height: 20)
            container.addSubview(clearButton)
        }

        let gearButton = FirstMouseButton(frame: NSRect(x: expandedWidth - 84,
                                                y: headerY + 5,
                                                width: 28, height: 24))
        gearButton.isBordered = false
        gearButton.contentTintColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        if let image = NSImage(systemSymbolName: "gearshape",
                               accessibilityDescription: "设置") {
            gearButton.image = image
        } else {
            gearButton.title = "设置"
            gearButton.font = NSFont.systemFont(ofSize: 11)
        }
        gearButton.target = self
        gearButton.action = #selector(openSettings)
        container.addSubview(gearButton)

        let collapseButton = FirstMouseButton(title: "收起", target: self,
                                      action: #selector(toggleCollapsed))
        collapseButton.isBordered = false
        collapseButton.font = NSFont.systemFont(ofSize: 11)
        collapseButton.contentTintColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        collapseButton.frame = NSRect(x: expandedWidth - 52, y: headerY + 7,
                                      width: 42, height: 20)
        container.addSubview(collapseButton)

        let divider = NSView(frame: NSRect(x: 14, y: headerY - 1,
                                           width: expandedWidth - 28, height: 1))
        divider.wantsLayer = true
        divider.layer?.backgroundColor =
            NSColor(calibratedWhite: 0, alpha: 0.07).cgColor
        container.addSubview(divider)

        var y = headerY
        if shown.isEmpty {
            y -= rowHeight
            let empty = makeLabel("暂无活动会话", size: 12,
                                  color: NSColor(calibratedWhite: 0.55, alpha: 1))
            empty.alignment = .center
            empty.frame = NSRect(x: 8, y: y + 14, width: expandedWidth - 16,
                                 height: 18)
            container.addSubview(empty)
            return
        }

        for task in shown {
            y -= rowHeight
            container.addSubview(makeRow(task, y: y, now: now))
            y -= rowGap
        }
        if overflow > 0 {
            y -= rowHeight
            let more = makeLabel("还有 \(overflow) 个会话…", size: 11,
                                 color: NSColor(calibratedWhite: 0.55, alpha: 1))
            more.alignment = .center
            more.frame = NSRect(x: 8, y: y + 14, width: expandedWidth - 16,
                                height: 18)
            container.addSubview(more)
        }
    }

    private var iconCache: [AIApp: NSImage] = [:]

    private func appIcon(for app: AIApp) -> NSImage {
        if let cached = iconCache[app] { return cached }
        let candidates = [
            "/Applications/\(app.bundleAppName).app",
            NSHomeDirectory() + "/Applications/\(app.bundleAppName).app",
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            let icon = NSWorkspace.shared.icon(forFile: path)
            iconCache[app] = icon
            return icon
        }
        let size = NSSize(width: 44, height: 44)
        let image = NSImage(size: size)
        image.lockFocus()
        app.brandColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 44, height: 44),
                     xRadius: 10, yRadius: 10).fill()
        let letter = String(app.displayName.prefix(1))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 24),
            .foregroundColor: NSColor.white,
        ]
        let textSize = letter.size(withAttributes: attrs)
        letter.draw(at: NSPoint(x: (44 - textSize.width) / 2,
                                y: (44 - textSize.height) / 2),
                    withAttributes: attrs)
        image.unlockFocus()
        iconCache[app] = image
        return image
    }

    private func makeRow(_ task: TaskItem, y: CGFloat, now: Date) -> RowView {
        let row = RowView(frame: NSRect(x: 6, y: y, width: expandedWidth - 12,
                                        height: rowHeight))
        row.onRightClick = { [weak self] event in self?.showMenu(event, task: task) }
        row.onMoved = { [weak self] in self?.savePosition() }
        row.onClick = { [weak self] in self?.rowClicked(task) }
        row.applyCardStyle()

        let needsAttention = task.state == .red
        if needsAttention {
            let accent = NSView(frame: NSRect(x: 0, y: 8, width: 3,
                                              height: rowHeight - 16))
            accent.wantsLayer = true
            accent.layer?.cornerRadius = 1.5
            accent.layer?.backgroundColor = task.state.color.cgColor
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let breathe = CABasicAnimation(keyPath: "opacity")
                breathe.fromValue = 1.0
                breathe.toValue = 0.2
                breathe.duration = 0.9
                breathe.autoreverses = true
                breathe.repeatCount = .infinity
                accent.layer?.add(breathe, forKey: "breathe")
            }
            row.addSubview(accent)
        }

        let iconSize = settings.iconSize
        // Brand-tinted plate so the small app icon reads at a glance.
        let plate = NSView(frame: NSRect(x: 7, y: rowHeight / 2 - iconSize / 2,
                                         width: iconSize, height: iconSize))
        plate.wantsLayer = true
        plate.layer?.cornerRadius = iconSize * 0.28
        plate.layer?.backgroundColor = task.app.brandColor.withAlphaComponent(0.16).cgColor
        plate.layer?.borderWidth = 1
        plate.layer?.borderColor = task.app.brandColor.withAlphaComponent(0.35).cgColor
        row.addSubview(plate)
        let iconView = NSImageView(frame: NSRect(x: 7 + iconSize * 0.1, y: rowHeight / 2 - iconSize * 0.4,
                                                 width: iconSize * 0.8, height: iconSize * 0.8))
        iconView.image = appIcon(for: task.app)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        if task.state == .green {
            iconView.alphaValue = 0.55
        }
        row.addSubview(iconView)

        let dot = makeLabel("●", size: 9, color: task.state.color)
        dot.alignment = .center
        dot.frame = NSRect(x: 7 + iconSize - 9, y: rowHeight / 2 - iconSize / 2 - 5, width: 12, height: 12)
        if task.state != .green
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dot.wantsLayer = true
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.25
            pulse.duration = 0.8
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            dot.layer?.add(pulse, forKey: "pulse")
        }
        row.addSubview(dot)

        let pillWidth = CGFloat(task.state.pillLabel.count) * 12 + 18
        let pillX = (expandedWidth - 12) - pillWidth - 10
        let pill = NSView(frame: NSRect(x: pillX, y: rowHeight / 2 - 11,
                                        width: pillWidth, height: 22))
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 11
        pill.layer?.backgroundColor =
            task.state.color.withAlphaComponent(0.14).cgColor
        let pillLabel = makeLabel(task.state.pillLabel, size: 11,
                                  color: task.state.color, bold: true)
        pillLabel.alignment = .center
        pillLabel.frame = NSRect(x: 0, y: 3, width: pillWidth, height: 16)
        pill.addSubview(pillLabel)
        row.addSubview(pill)

        let textX = 7 + iconSize + 7
        let textWidth = pillX - textX - 8
        let dimmed = task.state == .green
        let title = makeLabel(task.title, size: compact ? 12 : 13,
                              color: NSColor(calibratedWhite: 0.12,
                                             alpha: dimmed ? 0.55 : 1),
                              bold: true)
        title.frame = NSRect(x: textX,
                             y: settings.showPreview ? (compact ? 32 : 40)
                                                     : (compact ? 20 : 24),
                             width: textWidth, height: 18)
        row.addSubview(title)

        let subtitle = makeLabel(subtitleText(task, now: now), size: compact ? 10 : 11,
                                 color: NSColor(calibratedWhite: 0.52, alpha: 1))
        subtitle.frame = NSRect(x: textX,
                                y: settings.showPreview ? (compact ? 18 : 24)
                                                        : (compact ? 4 : 6),
                                width: textWidth, height: 16)
        row.addSubview(subtitle)
        rowSubtitles.append((task, subtitle))

        if settings.showPreview, !task.preview.isEmpty {
            let preview = makeLabel(task.preview, size: compact ? 10 : 11,
                                    color: NSColor(calibratedWhite: 0.35, alpha: 1))
            preview.frame = NSRect(x: textX, y: compact ? 3 : 5,
                                   width: expandedWidth - textX - 16, height: 16)
            row.addSubview(preview)
        }
        return row
    }

    private func buildCollapsed(now: Date) {
        let height: CGFloat = 38
        resizePanel(width: collapsedWidth, height: height)
        let row = RowView(frame: NSRect(x: 0, y: 0, width: collapsedWidth,
                                        height: height))
        row.onRightClick = { [weak self] event in self?.showMenu(event) }
        row.onMoved = { [weak self] in self?.savePosition() }
        row.onClick = { [weak self] in self?.toggleCollapsed() }

        // Three state dots with counts inside (red/yellow/green order =
        // needs-input / running / completed-unread); zero counts dimmed.
        let states: [TaskLightState] = [.red, .yellow, .green]
        let dotSize: CGFloat = 21
        let groupGap: CGFloat = 14
        let totalWidth = CGFloat(states.count) * dotSize
            + CGFloat(states.count - 1) * groupGap
        var x = (collapsedWidth - totalWidth) / 2
        for state in states {
            let count = tasks.filter { $0.state == state }.count
            let dot = NSView(frame: NSRect(x: x, y: (height - dotSize) / 2,
                                           width: dotSize, height: dotSize))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = dotSize / 2
            dot.layer?.backgroundColor = state.color
                .withAlphaComponent(count > 0 ? 1 : 0.18).cgColor
            let countLabel = makeLabel(
                "\(count)", size: 11,
                color: count > 0 ? .white
                    : NSColor(calibratedWhite: 0.55, alpha: 1),
                bold: true)
            countLabel.alignment = .center
            countLabel.frame = NSRect(x: 0, y: 3, width: dotSize, height: 15)
            dot.addSubview(countLabel)
            row.addSubview(dot)
            x += dotSize + groupGap
        }
        container.addSubview(row)
    }

    /// Resize keeping the top edge anchored, clamped to the visible screen.
    private func resizePanel(width: CGFloat, height: CGFloat) {
        let old = panel.frame
        var origin = NSPoint(x: old.origin.x, y: old.maxY - height)
        if let screen = panel.screen ?? NSScreen.main {
            let vf = screen.visibleFrame
            origin.x = min(max(origin.x, vf.minX), max(vf.minX, vf.maxX - width))
            origin.y = min(max(origin.y, vf.minY), max(vf.minY, vf.maxY - height))
        }
        let target = NSRect(x: origin.x, y: origin.y, width: width, height: height)
        if abs(old.width - width) > 1 || abs(old.height - height) > 1 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true)
        }
        container.frame = NSRect(x: 0, y: 0, width: width, height: height)
    }

    private func updateElapsed(now: Date) {
        for (task, label) in rowSubtitles {
            label.stringValue = subtitleText(task, now: now)
        }
    }

    // MARK: Actions

    @objc private func toggleCollapsed() {
        // Manual toggle: expanding by click pins the panel open so
        // hover-leave will not collapse it; collapsing unpins.
        pendingCollapse?.cancel()
        pendingCollapse = nil
        collapsed.toggle()
        pinnedOpen = !collapsed
        hoverExpanded = false
        UserDefaults.standard.set(collapsed, forKey: "collapsed")
        rebuildUI(force: true)
        savePosition()
    }

    private func hoverEntered() {
        pendingCollapse?.cancel()
        pendingCollapse = nil
        guard hoverExpandEnabled, collapsed, !hoverExpanded else { return }
        hoverExpanded = true
        rebuildUI(force: true)
    }

    private func hoverExited() {
        guard hoverExpandEnabled, hoverExpanded, !pinnedOpen else { return }
        pendingCollapse?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.hoverExpanded, !self.pinnedOpen else { return }
            // Re-check the pointer: resize animations can fire spurious
            // exits while the mouse is still inside the final frame.
            if self.panel.frame.insetBy(dx: -2, dy: -2)
                .contains(NSEvent.mouseLocation) {
                return
            }
            self.hoverExpanded = false
            self.rebuildUI(force: true)
        }
        pendingCollapse = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    @objc private func toggleHoverExpand() {
        UserDefaults.standard.set(!hoverExpandEnabled, forKey: "hoverExpand")
        applySettings()
    }

    @objc private func togglePinned() {
        pinnedOpen.toggle()
        if pinnedOpen {
            pendingCollapse?.cancel()
            pendingCollapse = nil
            collapsed = false
            hoverExpanded = false
            UserDefaults.standard.set(false, forKey: "collapsed")
        }
        rebuildUI(force: true)
    }

    private func rowClicked(_ task: TaskItem) {
        if task.app == .codex,
           let url = URL(string: "codex://threads/" + task.conversationId),
           NSWorkspace.shared.open(url) {
            if task.state == .green {
                stateStore.markRead(task: task)
                pollNow()
            }
            return
        }
        if task.app == .antigravity {
            // No deep link; exact jump via Accessibility sidebar click
            // (adapted from AITrafficLight, MIT). Falls back to activate.
            AntigravityJumper.jump(conversationId: task.conversationId,
                                   title: task.title)
            if task.state == .green {
                stateStore.markRead(task: task)
                pollNow()
            }
            return
        }
        // Muse: no session deep link; activate the app.
        // (hatch://thread/<uuid> tested 2026-12-28, does not open the chat.)
        let appName = task.app.bundleAppName
        if let app = NSWorkspace.shared.runningApplications
            .first(where: { $0.localizedName == appName }) {
            app.activate(options: [.activateAllWindows])
        } else {
            _ = NSWorkspace.shared.launchApplication(appName)
        }
        if task.state == .green {
            stateStore.markRead(task: task)
            pollNow()
        }
    }

    private func showMenu(_ event: NSEvent, task: TaskItem? = nil) {
        let menu = NSMenu()
        if let task {
            let dismissItem = NSMenuItem(title: "忽略这一行",
                                         action: #selector(dismissRow(_:)),
                                         keyEquivalent: "")
            dismissItem.target = self
            dismissItem.representedObject = task
            menu.addItem(dismissItem)
            menu.addItem(NSMenuItem.separator())
        }
        let hoverItem = NSMenuItem(title: "悬停展开",
                                   action: #selector(toggleHoverExpand),
                                   keyEquivalent: "")
        hoverItem.target = self
        hoverItem.state = hoverExpandEnabled ? .on : .off
        menu.addItem(hoverItem)
        if !displayCollapsed {
            let pinItem = NSMenuItem(title: "固定展开",
                                     action: #selector(togglePinned),
                                     keyEquivalent: "")
            pinItem.target = self
            pinItem.state = pinnedOpen ? .on : .off
            menu.addItem(pinItem)
        }
        let compactItem = NSMenuItem(title: "紧凑模式",
                                     action: #selector(toggleCompact),
                                     keyEquivalent: "")
        compactItem.target = self
        compactItem.state = compact ? .on : .off
        menu.addItem(compactItem)
        let muteItem = NSMenuItem(title: muted ? "取消静音" : "静音",
                                  action: #selector(toggleMuted),
                                  keyEquivalent: "")
        muteItem.target = self
        menu.addItem(muteItem)
        menu.addItem(NSMenuItem.separator())
        let settingsItem = NSMenuItem(title: "设置…",
                                      action: #selector(openSettings),
                                      keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let aboutItem = NSMenuItem(title: "关于",
                                   action: #selector(showAbout),
                                   keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)
        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出",
                                  action: #selector(quit),
                                  keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
        NSMenu.popUpContextMenu(menu, with: event, for: container)
    }

    @objc private func dismissRow(_ sender: NSMenuItem) {
        guard let task = sender.representedObject as? TaskItem else { return }
        stateStore.markRead(task: task)
        pollNow()
    }

    @objc private func clearUnread() {
        stateStore.markAllGreenRead(currentTasks: tasks)
        pollNow()
    }

    @objc private func toggleCompact() {
        UserDefaults.standard.set(!compact, forKey: "compact")
        applySettings()
    }

    @objc private func toggleMuted() {
        UserDefaults.standard.set(!muted, forKey: "muted")
        applySettings()
    }

    @objc private func openSettings() {

        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController { [weak self] in
                self?.applySettings()
            }
        }
        settingsWindowController?.show()
    }

    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "AI 状态"
        alert.informativeText = "版本 \(appVersion)\n监控 Codex / Antigravity / Muse 会话状态。本地只读，不联网。"
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}


// MARK: - Settings window

/// Simple AppKit form. Every change writes UserDefaults and calls
/// `onChange` so the panel applies it live. Single instance, reused.
// MARK: - Antigravity exact jump (adapted from AITrafficLight, MIT)

enum AntigravityJumper {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Activate Antigravity, then click the sidebar link for this
    /// conversation. AX work runs on a background queue with retries
    /// (sidebar may need time to render after activation).
    static func jump(conversationId: String, title: String) {
        guard let app = runningApp() else {
            _ = NSWorkspace.shared.launchApplication("Antigravity")
            return
        }
        app.activate(options: [.activateAllWindows])
        guard isTrusted else {
            // Prompt once; macOS shows its own dialog. Still just activated.
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(opts as CFDictionary)
            return
        }
        let pid = app.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                if focusConversation(pid: pid, id: conversationId, title: title) {
                    return
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }

    private static func runningApp() -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications
        if let exact = apps.first(where: { $0.bundleIdentifier == "com.google.antigravity" }) {
            return exact
        }
        return apps.first(where: { $0.bundleIdentifier?.hasPrefix("com.google.antigravity") == true })
            ?? apps.first(where: { $0.localizedName == "Antigravity" })
    }

    private static func focusConversation(pid: pid_t, id: String, title: String) -> Bool {
        let windows = candidateWindows(pid: pid)
        guard !windows.isEmpty else { return false }
        var exact: (AXUIElement, AXUIElement)?
        var fallback: (AXUIElement, AXUIElement)?
        let deadline = Date().addingTimeInterval(0.45)
        for window in windows {
            if exact != nil || Date() >= deadline { break }
            var visited = 0
            func walk(_ el: AXUIElement, depth: Int) {
                if exact != nil || depth > 36 || visited > 6000 || Date() >= deadline { return }
                visited += 1
                if attr(el, kAXRoleAttribute) == "AXLink" {
                    let url = attr(el, kAXURLAttribute)
                    if !url.isEmpty && matchesConversationURL(url, id: id) {
                        exact = (window, el)
                        return
                    }
                    if fallback == nil && !title.isEmpty {
                        var cand = attr(el, kAXDescriptionAttribute)
                        if cand.isEmpty { cand = attr(el, kAXTitleAttribute) }
                        if cand.isEmpty { cand = firstStaticText(el) }
                        if titleMatches(cand, title) { fallback = (window, el) }
                    }
                    return
                }
                for child in children(el) {
                    if exact != nil || Date() >= deadline { break }
                    walk(child, depth: depth + 1)
                }
            }
            walk(window, depth: 0)
        }
        guard let target = exact ?? fallback else {
            return false
        }
        _ = AXUIElementPerformAction(target.0, kAXRaiseAction as CFString)
        _ = AXUIElementPerformAction(target.1, "AXScrollToVisible" as CFString)
        Thread.sleep(forTimeInterval: 0.15)
        if elementCenter(target.1) != nil {
            // AXPress is a no-op on Chromium web content. Focus the
            // link, then send Return to the process (no cursor move).
            _ = AXUIElementSetAttributeValue(target.1, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.08)
            let src = CGEventSource(stateID: .hidSystemState)
            CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true)?.postToPid(pid)
            Thread.sleep(forTimeInterval: 0.04)
            CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false)?.postToPid(pid)
            return true
        }
        let press = AXUIElementPerformAction(target.1, kAXPressAction as CFString)
        return press == .success
    }

    private static func candidateWindows(pid: pid_t) -> [AXUIElement] {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        var out: [AXUIElement] = []
        func add(_ el: AXUIElement) {
            if !out.contains(where: { CFEqual($0, el) }) { out.append(el) }
        }
        for key in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, key as CFString, &ref) == .success,
               let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                add(ref as! AXUIElement)
            }
        }
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
           let windows = ref as? [AXUIElement] {
            let standard = windows.filter { attr($0, kAXSubroleAttribute) == kAXStandardWindowSubrole as String }
            let others = windows.filter { attr($0, kAXSubroleAttribute) != kAXStandardWindowSubrole as String }
            (standard + others).forEach(add)
        }
        return out
    }

    static func matchesConversationURL(_ raw: String, id: String) -> Bool {
        let target = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        let parts: [String]
        if let url = URL(string: raw) {
            parts = url.pathComponents
        } else {
            let head = raw.split(separator: "?").first.map(String.init) ?? raw
            parts = head.split(separator: "/").map(String.init)
        }
        let cleaned = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "/" }
        guard cleaned.count >= 2 else { return false }
        for i in 0..<(cleaned.count - 1) {
            if cleaned[i].caseInsensitiveCompare("c") == .orderedSame,
               cleaned[i + 1].caseInsensitiveCompare(target) == .orderedSame {
                return true
            }
        }
        return false
    }

    private static func titleMatches(_ cand: String, _ target: String) -> Bool {
        let a = normalize(cand).lowercased(), b = normalize(target).lowercased()
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        return a.count >= 8 && b.count >= 8 && (b.hasPrefix(a) || a.hasPrefix(b))
    }

    private static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func elementCenter(_ el: AXUIElement) -> CGPoint? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGPoint(x: point.x + size.width / 2, y: point.y + size.height / 2)
    }

    private static func children(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else { return [] }
        return arr
    }

    private static func firstStaticText(_ el: AXUIElement) -> String {
        for child in children(el) where attr(child, kAXRoleAttribute) == kAXStaticTextRole as String {
            let v = attr(child, kAXValueAttribute)
            if !v.isEmpty { return v }
        }
        return ""
    }

    private static func attr(_ el: AXUIElement, _ key: String) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, key as CFString, &ref) == .success, let ref else { return "" }
        if let str = ref as? String {
            return str.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let url = ref as? URL { return url.absoluteString }
        return ""
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let onChange: () -> Void
    private var loginCheckbox: NSButton?
    private var loginStatusLabel: NSTextField?
    private var axStatusLabel: NSTextField?

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        super.init()
    }

    func show() {

        if window == nil { buildWindow() }

        refreshLoginItem()
        refreshAccessibility()
        // LSUIElement app: activate() + floating level + orderFrontRegardless,
        // otherwise the window can open behind other apps / on another Space
        // and look like the menu item did nothing.
        if #available(macOS 14.0, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
        window?.level = .floating
        window?.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()

    }

    private func buildWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        win.title = "AI 状态设置"
        win.appearance = NSAppearance(named: .aqua)  // always light
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()

        let s = Settings.current
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)

        func section(_ title: String) {
            let label = makeLabel(title, size: 12,
                                  color: NSColor(calibratedWhite: 0.45, alpha: 1),
                                  bold: true)
            stack.addArrangedSubview(label)
        }
        func checkbox(_ title: String, key: String, value: Bool) {
            let box = NSButton(checkboxWithTitle: title, target: self,
                               action: #selector(checkboxChanged(_:)))
            box.identifier = NSUserInterfaceItemIdentifier(key)
            box.state = value ? .on : .off
            stack.addArrangedSubview(box)
        }
        func popup(_ title: String, key: String, options: [(String, Double)],
                   current: Double) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.addArrangedSubview(makeLabel(title, size: 12,
                                             color: NSColor(calibratedWhite: 0.12, alpha: 1)))
            let pop = NSPopUpButton(frame: .zero, pullsDown: false)
            pop.identifier = NSUserInterfaceItemIdentifier(key)
            for (label, value) in options {
                pop.addItem(withTitle: label)
                pop.lastItem?.representedObject = NSNumber(value: value)
            }
            if let idx = options.firstIndex(where: { $0.1 == current }) {
                pop.selectItem(at: idx)
            }
            pop.target = self
            pop.action = #selector(popupChanged(_:))
            row.addArrangedSubview(pop)
            stack.addArrangedSubview(row)
        }

        section("显示哪些应用")
        checkbox("Codex", key: "showCodex", value: s.showCodex)
        checkbox("Antigravity", key: "showAntigravity", value: s.showAntigravity)
        checkbox("Muse", key: "showMuse", value: s.showMuse)

        section("外观")
        popup("最多显示行数", key: "maxRows",
              options: (2...8).map { ("\($0) 行", Double($0)) },
              current: Double(s.maxRows))
        popup("窗口宽度", key: "windowWidth",
              options: [("窄 260", 260), ("标准 300", 300), ("宽 340", 340)],
              current: Double(s.windowWidth))
        popup("图标大小", key: "iconSize",
              options: [("小 28", 28), ("标准 34", 34), ("大 40", 40)],
              current: Double(s.iconSize))
        checkbox("紧凑模式", key: "compact", value: s.compact)
        checkbox("悬停展开", key: "hoverExpand", value: s.hoverExpand)
        checkbox("显示最后一条消息预览", key: "showPreview", value: s.showPreview)
        checkbox("显示当前工具", key: "showCurrentTool", value: s.showCurrentTool)

        section("声音")
        checkbox("声音", key: "soundEnabled", value: !s.muted)
        checkbox("等你处理提示音", key: "soundRed", value: s.soundRed)
        checkbox("完成提示音", key: "soundGreen", value: s.soundGreen)

        section("行为")
        popup("轮询间隔", key: "pollInterval",
              options: [("1 秒", 1), ("1.5 秒", 1.5), ("3 秒", 3), ("5 秒", 5)],
              current: s.pollInterval)
        popup("已完成未看保留", key: "greenRetentionMinutes",
              options: [("30 分钟", 30), ("2 小时", 120), ("不过期", 0)],
              current: Double(s.greenRetentionMinutes))

        let loginBox = NSButton(checkboxWithTitle: "开机自启", target: self,
                                action: #selector(loginItemChanged(_:)))
        loginCheckbox = loginBox
        stack.addArrangedSubview(loginBox)
        let loginStatus = makeLabel("", size: 11,
                                    color: NSColor(calibratedWhite: 0.55, alpha: 1))
        loginStatusLabel = loginStatus
        stack.addArrangedSubview(loginStatus)

        section("Antigravity 精确跳转")
        let axStatus = makeLabel("", size: 11,
                                 color: NSColor(calibratedWhite: 0.55, alpha: 1))
        axStatusLabel = axStatus
        stack.addArrangedSubview(axStatus)
        let axButton = NSButton(title: "打开系统设置", target: self,
                                action: #selector(openAccessibilitySettings))
        stack.addArrangedSubview(axButton)

        // No scroll view: a doc.width == scroll.width constraint looped
        // layout on the main thread and the window never appeared.
        stack.frame = win.contentLayoutRect
        stack.autoresizingMask = [.width, .height]
        win.contentView = stack
        window = win

    }

    @objc private func checkboxChanged(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        let value = sender.state == .on
        if key == "soundEnabled" {
            UserDefaults.standard.set(!value, forKey: "muted")
        } else {
            UserDefaults.standard.set(value, forKey: key)
        }
        onChange()
    }

    @objc private func popupChanged(_ sender: NSPopUpButton) {
        guard let key = sender.identifier?.rawValue,
              let number = sender.selectedItem?.representedObject as? NSNumber
        else { return }
        if key == "maxRows" || key == "greenRetentionMinutes" {
            UserDefaults.standard.set(number.intValue, forKey: key)
        } else {
            UserDefaults.standard.set(number.doubleValue, forKey: key)
        }
        onChange()
    }

    // MARK: Login item (SMAppService, macOS 13+)

    private func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        loginCheckbox?.state = status == .enabled ? .on : .off
        switch status {
        case .enabled:
            loginStatusLabel?.stringValue = "已注册为登录项"
        case .requiresApproval:
            loginStatusLabel?.stringValue = "需在 系统设置 → 通用 → 登录项 中批准"
        case .notRegistered, .notFound:
            loginStatusLabel?.stringValue = "未注册（需以 .app 形式运行）"
        @unknown default:
            loginStatusLabel?.stringValue = ""
        }
    }

    private func refreshAccessibility() {
        axStatusLabel?.stringValue = AntigravityJumper.isTrusted
            ? "辅助功能权限已开启，点击可直达会话"
            : "未开启辅助功能权限，点击只激活应用"
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func loginItemChanged(_ sender: NSButton) {
        do {
            if sender.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginStatusLabel?.stringValue = "设置失败：\(error.localizedDescription)"
        }
        refreshLoginItem()
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()


import Foundation

/// 把 PinShell 的 Claude Code hook 安装到用户级 `~/.claude`：
///
/// - 复制 hook 脚本到 `~/.claude/hooks/pinshell-claude-bot-hook.js`
/// - 把 6 个事件合并进 `~/.claude/settings.json`，保留其他 hooks 与配置
/// - 写入前备份 settings；重复执行幂等
///
/// 允许通过 `CLAUDE_CONFIG_DIR` 指定其他 Claude Code 配置目录（测试也用这个）。
public struct ClaudeCodeHookPaths: Equatable, Sendable {
    public var configDirectory: URL
    public var settingsURL: URL
    public var hooksDirectory: URL
    public var scriptURL: URL
}

public struct ClaudeCodeHookResult: Equatable, Sendable {
    public var paths: ClaudeCodeHookPaths
    public var registeredEvents: [String]
    public var settingsChanged: Bool
    public var scriptChanged: Bool
    public var backupPath: String?
}

public struct ClaudeCodeHookStatus: Equatable, Sendable {
    public var paths: ClaudeCodeHookPaths
    public var settingsExists: Bool
    public var settingsValid: Bool
    public var scriptInstalled: Bool
    /// nil 表示没有提供源脚本，无法比较。
    public var scriptMatchesSource: Bool?
    public var registeredEvents: [String]
    public var missingEvents: [String]
    /// 注册了但命令路径不是当前安装路径。
    public var pathMismatch: Bool
    public var installed: Bool
    public var needsUpdate: Bool
}

public enum ClaudeCodeHookError: Error, LocalizedError, Equatable {
    case sourceScriptMissing(URL)
    case invalidSettings(URL)
    case invalidHooksStructure(URL)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .sourceScriptMissing(let url):
            return "hook script not found: \(url.path)"
        case .invalidSettings(let url):
            return "\(url.path) is not a valid JSON object"
        case .invalidHooksStructure(let url):
            return "\(url.path) has an unexpected hooks structure"
        case .writeFailed(let message):
            return message
        }
    }
}

public enum ClaudeCodeHookInstaller {
    public static let scriptFileName = "pinshell-claude-bot-hook.js"
    public static let events = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "Notification",
        "Stop",
        "SessionEnd"
    ]

    public static func paths(in context: MCPClientContext = .current) -> ClaudeCodeHookPaths {
        let directory: URL
        if let raw = context.environment["CLAUDE_CONFIG_DIR"], !raw.isEmpty {
            directory = context.expand(raw)
        } else {
            directory = context.home.appendingPathComponent(".claude", isDirectory: true)
        }
        let hooks = directory.appendingPathComponent("hooks", isDirectory: true)
        return ClaudeCodeHookPaths(
            configDirectory: directory,
            settingsURL: directory.appendingPathComponent("settings.json"),
            hooksDirectory: hooks,
            scriptURL: hooks.appendingPathComponent(scriptFileName)
        )
    }

    public static func install(from sourceScript: URL,
                               in context: MCPClientContext = .current) throws -> ClaudeCodeHookResult {
        let paths = paths(in: context)
        let manager = context.fileManager
        guard manager.fileExists(atPath: sourceScript.path) else {
            throw ClaudeCodeHookError.sourceScriptMissing(sourceScript)
        }
        let scriptData = try Data(contentsOf: sourceScript)

        // 先校验 settings，避免配置损坏时仍然写入脚本造成半安装。
        let existingRoot = try loadRoot(at: paths.settingsURL, context: context)
        let existingNormalized = existingRoot.map { normalizedData($0) }

        var root = existingRoot ?? [:]
        var hooks = try validatedHooks(in: root, url: paths.settingsURL)
        hooks = try removingOurHooks(from: hooks, url: paths.settingsURL)

        let command = hookCommand(scriptPath: paths.scriptURL.path)
        let entry: [String: Any] = ["type": "command", "command": command]
        for event in events {
            var groups = hooks[event] as? [[String: Any]] ?? []
            groups.append(["hooks": [entry]])
            hooks[event] = groups
        }
        root["hooks"] = hooks

        let newData = normalizedData(root)
        let settingsChanged = existingNormalized != newData

        try manager.createDirectory(at: paths.hooksDirectory,
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        var scriptChanged = false
        let existingScript = try? Data(contentsOf: paths.scriptURL)
        if existingScript != scriptData {
            try writeAtomically(scriptData, to: paths.scriptURL, context: context)
            scriptChanged = true
        }
        let attributes = try? manager.attributesOfItem(atPath: paths.scriptURL.path)
        let permissions = (attributes?[.posixPermissions] as? NSNumber)?.intValue
        if permissions != 0o755 {
            try? manager.setAttributes([.posixPermissions: 0o755],
                                       ofItemAtPath: paths.scriptURL.path)
            scriptChanged = true
        }

        var backupPath: String?
        if settingsChanged {
            if manager.fileExists(atPath: paths.settingsURL.path) {
                backupPath = try backupSettings(paths.settingsURL, context: context)?.path
            }
            try writeAtomically(newData, to: paths.settingsURL, context: context)
        }

        return ClaudeCodeHookResult(paths: paths,
                                    registeredEvents: events,
                                    settingsChanged: settingsChanged,
                                    scriptChanged: scriptChanged,
                                    backupPath: backupPath)
    }

    public static func uninstall(in context: MCPClientContext = .current) throws -> ClaudeCodeHookResult {
        let paths = paths(in: context)
        let manager = context.fileManager
        var settingsChanged = false
        var backupPath: String?

        if let existingRoot = try loadRoot(at: paths.settingsURL, context: context) {
            let existingNormalized = normalizedData(existingRoot)
            var root = existingRoot
            let hooks = try validatedHooks(in: root, url: paths.settingsURL)
            let cleaned = try removingOurHooks(from: hooks, url: paths.settingsURL)
            root["hooks"] = cleaned
            let newData = normalizedData(root)
            if newData != existingNormalized {
                backupPath = try backupSettings(paths.settingsURL, context: context)?.path
                try writeAtomically(newData, to: paths.settingsURL, context: context)
                settingsChanged = true
            }
        }

        var scriptChanged = false
        if manager.fileExists(atPath: paths.scriptURL.path) {
            try manager.removeItem(at: paths.scriptURL)
            scriptChanged = true
        }
        try? manager.removeItem(at: paths.hooksDirectory)

        return ClaudeCodeHookResult(paths: paths,
                                    registeredEvents: [],
                                    settingsChanged: settingsChanged,
                                    scriptChanged: scriptChanged,
                                    backupPath: backupPath)
    }

    public static func status(sourceScript: URL?,
                              in context: MCPClientContext = .current) -> ClaudeCodeHookStatus {
        let paths = paths(in: context)
        let manager = context.fileManager
        let settingsExists = manager.fileExists(atPath: paths.settingsURL.path)
        var settingsValid = true
        var root: [String: Any] = [:]
        if settingsExists {
            do {
                root = try loadRoot(at: paths.settingsURL, context: context) ?? [:]
            } catch {
                settingsValid = false
            }
        }
        var hooks: [String: Any] = [:]
        if settingsValid {
            do {
                hooks = try validatedHooks(in: root, url: paths.settingsURL)
            } catch {
                settingsValid = false
            }
        }

        var registered: [String] = []
        var pathMismatch = false
        for event in events {
            guard let groups = hooks[event] as? [[String: Any]] else { continue }
            let commands = groups
                .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
                .compactMap { $0["command"] as? String }
                .filter { isOurHookCommand($0) }
            guard !commands.isEmpty else { continue }
            registered.append(event)
            if commands.contains(where: { !$0.contains(paths.scriptURL.path) }) {
                pathMismatch = true
            }
        }

        let missing = events.filter { !registered.contains($0) }
        let scriptInstalled = manager.fileExists(atPath: paths.scriptURL.path)
        var scriptMatchesSource: Bool?
        if let sourceScript,
           manager.fileExists(atPath: sourceScript.path),
           manager.fileExists(atPath: paths.scriptURL.path) {
            scriptMatchesSource = (try? Data(contentsOf: sourceScript))
                == (try? Data(contentsOf: paths.scriptURL))
        }
        let installed = settingsValid && missing.isEmpty && scriptInstalled
        let needsUpdate = !installed || pathMismatch || scriptMatchesSource == false

        return ClaudeCodeHookStatus(
            paths: paths,
            settingsExists: settingsExists,
            settingsValid: settingsValid,
            scriptInstalled: scriptInstalled,
            scriptMatchesSource: scriptMatchesSource,
            registeredEvents: registered,
            missingEvents: missing,
            pathMismatch: pathMismatch,
            installed: installed,
            needsUpdate: needsUpdate
        )
    }

    // MARK: - Settings

    private static func loadRoot(at url: URL,
                                 context: MCPClientContext) throws -> [String: Any]? {
        let manager = context.fileManager
        guard manager.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let blank = data.allSatisfy { byte in
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
        guard !blank else { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw ClaudeCodeHookError.invalidSettings(url)
        }
        guard let root = object as? [String: Any] else {
            throw ClaudeCodeHookError.invalidSettings(url)
        }
        return root
    }

    private static func validatedHooks(in root: [String: Any],
                                       url: URL) throws -> [String: Any] {
        guard let raw = root["hooks"] else { return [:] }
        guard let hooks = raw as? [String: Any] else {
            throw ClaudeCodeHookError.invalidHooksStructure(url)
        }
        for (_, value) in hooks {
            guard let groups = value as? [[String: Any]] else {
                throw ClaudeCodeHookError.invalidHooksStructure(url)
            }
            for group in groups {
                guard group["hooks"] is [[String: Any]] else {
                    throw ClaudeCodeHookError.invalidHooksStructure(url)
                }
            }
        }
        return hooks
    }

    private static func removingOurHooks(from hooks: [String: Any],
                                         url: URL) throws -> [String: Any] {
        var result: [String: Any] = [:]
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else {
                throw ClaudeCodeHookError.invalidHooksStructure(url)
            }
            var kept: [[String: Any]] = []
            for group in groups {
                guard let hookList = group["hooks"] as? [[String: Any]] else {
                    throw ClaudeCodeHookError.invalidHooksStructure(url)
                }
                let filtered = hookList.filter { !isOurHook($0) }
                guard !filtered.isEmpty else { continue }
                var next = group
                next["hooks"] = filtered
                kept.append(next)
            }
            if !kept.isEmpty {
                result[event] = kept
            }
        }
        return result
    }

    private static func isOurHook(_ hook: [String: Any]) -> Bool {
        guard let command = hook["command"] as? String else { return false }
        return isOurHookCommand(command)
    }

    private static func isOurHookCommand(_ command: String) -> Bool {
        command.contains(scriptFileName)
    }

    private static func hookCommand(scriptPath: String) -> String {
        let escaped = scriptPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "/usr/bin/env node \"\(escaped)\""
    }

    private static func normalizedData(_ object: [String: Any]) -> Data {
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: options) else {
            return Data()
        }
        data.append(0x0A)
        return data
    }

    private static func backupSettings(_ url: URL,
                                       context: MCPClientContext) throws -> URL? {
        let manager = context.fileManager
        guard manager.fileExists(atPath: url.path) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let directory = url.deletingLastPathComponent()
        var candidate = directory.appendingPathComponent(
            "\(url.lastPathComponent).pinshell-backup-\(stamp)")
        var index = 2
        while manager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(
                "\(url.lastPathComponent).pinshell-backup-\(stamp)-\(index)")
            index += 1
        }
        do {
            try manager.copyItem(at: url, to: candidate)
            return candidate
        } catch {
            throw ClaudeCodeHookError.writeFailed(
                "could not back up \(url.path): \(error.localizedDescription)")
        }
    }

    private static func writeAtomically(_ data: Data,
                                        to url: URL,
                                        context: MCPClientContext) throws {
        let manager = context.fileManager
        do {
            try context.createConfigDirectory(for: url)
            let permissions = (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions]
            try data.write(to: url, options: .atomic)
            try? manager.setAttributes([.posixPermissions: permissions ?? 0o600],
                                       ofItemAtPath: url.path)
        } catch {
            throw ClaudeCodeHookError.writeFailed(
                "could not write \(url.path): \(error.localizedDescription)")
        }
    }
}

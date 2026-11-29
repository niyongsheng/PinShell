import XCTest
@testable import PinShellCore

final class ClaudeCodeHookInstallerTests: XCTestCase {
    private var temp: URL!
    private var context: MCPClientContext!
    private var source: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        context = MCPClientContext(home: temp, environment: [:], fileManager: .default)
        source = temp.appendingPathComponent("source-hook.js")
        try "#!/usr/bin/env node\nconsole.log('hook')\n"
            .write(to: source, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testInstallCreatesSettingsAndScript() throws {
        let result = try ClaudeCodeHookInstaller.install(from: source, in: context)

        XCTAssertTrue(result.settingsChanged)
        XCTAssertTrue(result.scriptChanged)
        XCTAssertNil(result.backupPath)
        XCTAssertEqual(result.registeredEvents, ClaudeCodeHookInstaller.events)

        let manager = FileManager.default
        XCTAssertTrue(manager.fileExists(atPath: result.paths.scriptURL.path))
        let attributes = try manager.attributesOfItem(atPath: result.paths.scriptURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)

        let root = try loadJSON(result.paths.settingsURL)
        let hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        XCTAssertEqual(Set(hooks.keys), Set(ClaudeCodeHookInstaller.events))
        for event in ClaudeCodeHookInstaller.events {
            let command = try firstCommand(in: hooks, event: event)
            XCTAssertTrue(command.hasPrefix("/usr/bin/env node \""))
            XCTAssertTrue(command.contains(result.paths.scriptURL.path))
        }
    }

    func testInstallIsIdempotent() throws {
        _ = try ClaudeCodeHookInstaller.install(from: source, in: context)
        let second = try ClaudeCodeHookInstaller.install(from: source, in: context)

        XCTAssertFalse(second.settingsChanged)
        XCTAssertFalse(second.scriptChanged)
        XCTAssertNil(second.backupPath)

        let hooks = try XCTUnwrap(try loadJSON(second.paths.settingsURL)["hooks"] as? [String: Any])
        for event in ClaudeCodeHookInstaller.events {
            let groups = try XCTUnwrap(hooks[event] as? [[String: Any]])
            let commands = groups.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
                .compactMap { $0["command"] as? String }
                .filter { $0.contains(ClaudeCodeHookInstaller.scriptFileName) }
            XCTAssertEqual(commands.count, 1, event)
        }
    }

    func testInstallPreservesOtherHooksAndKeys() throws {
        let settingsURL = temp.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "model": "opus",
            "hooks": [
                "Stop": [
                    ["hooks": [["type": "command", "command": "echo custom-stop"]]],
                    ["hooks": [["type": "command",
                                "command": "/usr/bin/env node /old/place/pinshell-claude-bot-hook.js"]]]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: existing,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: settingsURL)

        let result = try ClaudeCodeHookInstaller.install(from: source, in: context)
        let root = try loadJSON(settingsURL)
        XCTAssertEqual(root["model"] as? String, "opus")
        let stopCommands = try allCommands(in: root, event: "Stop")
        XCTAssertTrue(stopCommands.contains("echo custom-stop"))
        XCTAssertFalse(stopCommands.contains { $0.contains("/old/place/") })
        XCTAssertEqual(stopCommands.filter { $0.contains(ClaudeCodeHookInstaller.scriptFileName) }.count, 1)
        XCTAssertNotNil(result.backupPath)
    }

    func testUninstallRemovesOnlyOurHooks() throws {
        let settingsURL = temp.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "hooks": [
                "Stop": [["hooks": [["type": "command", "command": "echo custom-stop"]]]]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: existing,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: settingsURL)

        _ = try ClaudeCodeHookInstaller.install(from: source, in: context)
        let result = try ClaudeCodeHookInstaller.uninstall(in: context)

        XCTAssertTrue(result.settingsChanged)
        XCTAssertTrue(result.scriptChanged)
        XCTAssertNotNil(result.backupPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.paths.scriptURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.paths.hooksDirectory.path))

        let root = try loadJSON(settingsURL)
        let hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        XCTAssertEqual(Set(hooks.keys), ["Stop"])
        XCTAssertEqual(try allCommands(in: root, event: "Stop"), ["echo custom-stop"])
    }

    func testInvalidSettingsDoesNotInstallScript() throws {
        let settingsURL = temp.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let invalid = Data("{ not json".utf8)
        try invalid.write(to: settingsURL)

        XCTAssertThrowsError(try ClaudeCodeHookInstaller.install(from: source, in: context)) { error in
            guard case ClaudeCodeHookError.invalidSettings = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: temp.appendingPathComponent(
                ".claude/hooks/pinshell-claude-bot-hook.js").path))
        XCTAssertEqual(try Data(contentsOf: settingsURL), invalid)
    }

    func testConfigDirectoryOverride() throws {
        let custom = temp.appendingPathComponent("custom-claude", isDirectory: true)
        var envContext = context!
        envContext.environment = ["CLAUDE_CONFIG_DIR": custom.path]

        let result = try ClaudeCodeHookInstaller.install(from: source, in: envContext)
        XCTAssertEqual(result.paths.configDirectory.path, custom.path)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: custom.appendingPathComponent("settings.json").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: custom.appendingPathComponent("hooks/pinshell-claude-bot-hook.js").path))
    }

    func testStatusReportsInstallAndDrift() throws {
        let initial = ClaudeCodeHookInstaller.status(sourceScript: source, in: context)
        XCTAssertFalse(initial.installed)
        XCTAssertTrue(initial.settingsValid)
        XCTAssertFalse(initial.settingsExists)
        XCTAssertEqual(initial.missingEvents, ClaudeCodeHookInstaller.events)

        _ = try ClaudeCodeHookInstaller.install(from: source, in: context)
        let installed = ClaudeCodeHookInstaller.status(sourceScript: source, in: context)
        XCTAssertTrue(installed.installed)
        XCTAssertTrue(installed.scriptInstalled)
        XCTAssertEqual(installed.registeredEvents, ClaudeCodeHookInstaller.events)
        XCTAssertEqual(installed.scriptMatchesSource, true)
        XCTAssertFalse(installed.needsUpdate)

        let installedScript = installed.paths.scriptURL
        try "# drift\n".write(to: installedScript, atomically: true, encoding: .utf8)
        let drifted = ClaudeCodeHookInstaller.status(sourceScript: source, in: context)
        XCTAssertEqual(drifted.scriptMatchesSource, false)
        XCTAssertTrue(drifted.needsUpdate)
    }

    // MARK: - Helpers

    private func loadJSON(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func firstCommand(in hooks: [String: Any], event: String) throws -> String {
        let root: [String: Any] = ["hooks": hooks]
        let commands = try allCommands(in: root, event: event)
        return try XCTUnwrap(commands.first)
    }

    private func allCommands(in root: [String: Any], event: String) throws -> [String] {
        let hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        let groups = try XCTUnwrap(hooks[event] as? [[String: Any]])
        return groups
            .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["command"] as? String }
    }
}

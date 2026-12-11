import XCTest
import SQLite3
@testable import Ping_Island

final class AntigravityIntegrationTests: XCTestCase {
    func testManagedProfileUsesNativePluginDirectory() throws {
        let profile = try XCTUnwrap(
            ClientProfileRegistry.managedHookProfile(id: "antigravity-hooks")
        )

        XCTAssertEqual(profile.title, "Antigravity CLI")
        XCTAssertEqual(profile.installationKind, .pluginDirectory)
        XCTAssertEqual(profile.brand, .gemini)
        XCTAssertEqual(profile.logoAssetName, "GeminiLogo")
        XCTAssertTrue(profile.prefersBundledLogoOverAppIcon)
        XCTAssertEqual(
            profile.primaryConfigurationURL.path,
            NSHomeDirectory() + "/.gemini/antigravity-cli/plugins/ping-island"
        )
        XCTAssertEqual(
            Set(profile.events.map(\.name)),
            ["PreToolUse", "PostToolUse", "PreInvocation", "PostInvocation", "Stop"]
        )
    }

    func testGeneratedPluginUsesOfficialManifestAndNamespacedHookSchema() throws {
        let profile = try XCTUnwrap(
            ClientProfileRegistry.managedHookProfile(id: "antigravity-hooks")
        )
        let files = HookInstaller.managedPluginDirectoryFiles(for: profile)
        let manifestData = try XCTUnwrap(files["plugin.json"]?.data(using: .utf8))
        let hooksData = try XCTUnwrap(files["hooks.json"]?.data(using: .utf8))
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        )
        let hooksRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: hooksData) as? [String: Any]
        )
        let hooks = try XCTUnwrap(hooksRoot["ping-island"] as? [String: Any])

        XCTAssertEqual(Set(files.keys), ["plugin.json", "hooks.json"])
        XCTAssertEqual(manifest["name"] as? String, "ping-island")
        XCTAssertEqual(
            manifest["$schema"] as? String,
            "https://antigravity.google/schemas/v1/plugin.json"
        )
        XCTAssertTrue(
            (manifest["description"] as? String)?
                .contains("Ping Island managed integration: antigravity-hooks") == true
        )

        let preToolEntries = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        let preToolEntry = try XCTUnwrap(preToolEntries.first)
        XCTAssertEqual(preToolEntry["matcher"] as? String, ".*")
        let preToolCommands = try XCTUnwrap(preToolEntry["hooks"] as? [[String: Any]])
        let preToolCommand = try XCTUnwrap(preToolCommands.first?["command"] as? String)
        XCTAssertTrue(preToolCommand.contains("--client-kind antigravity"))
        XCTAssertTrue(preToolCommand.contains("--event PreToolUse"))

        let invocationEntries = try XCTUnwrap(hooks["PreInvocation"] as? [[String: Any]])
        let invocationCommand = try XCTUnwrap(invocationEntries.first?["command"] as? String)
        XCTAssertTrue(invocationCommand.contains("--event PreInvocation"))
        XCTAssertNil(invocationEntries.first?["hooks"])
    }

    func testRemotePluginUsesRemoteBridgeAndSocket() throws {
        let profile = try XCTUnwrap(
            ClientProfileRegistry.managedHookProfile(id: "antigravity-hooks")
        )
        let files = HookInstaller.managedPluginDirectoryFiles(
            for: profile,
            bridgeArguments: [
                "/root/.ping-island/bin/ping-island-bridge",
                "--source", "gemini",
                "--client-kind", "antigravity"
            ],
            bridgeEnvironment: [
                "ISLAND_SOCKET_PATH": "/root/.ping-island/run/agent-hook.sock"
            ]
        )
        let hooksData = try XCTUnwrap(files["hooks.json"]?.data(using: .utf8))
        let hooksRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: hooksData) as? [String: Any]
        )
        let hooks = try XCTUnwrap(hooksRoot["ping-island"] as? [String: Any])
        let preToolEntries = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        let preToolCommands = try XCTUnwrap(preToolEntries.first?["hooks"] as? [[String: Any]])
        let command = try XCTUnwrap(preToolCommands.first?["command"] as? String)

        XCTAssertTrue(command.contains("/root/.ping-island/bin/ping-island-bridge"))
        XCTAssertTrue(command.contains("ISLAND_SOCKET_PATH="))
        XCTAssertTrue(command.contains("/root/.ping-island/run/agent-hook.sock"))
        XCTAssertFalse(command.contains(NSHomeDirectory() + "/.ping-island/bin"))
    }

    func testRuntimeProfileKeepsAntigravityIdentityWithGeminiMascot() {
        let profile = ClientProfileRegistry.matchRuntimeProfile(
            provider: .gemini,
            explicitKind: "agy",
            explicitName: "Antigravity CLI",
            explicitBundleIdentifier: nil,
            terminalBundleIdentifier: nil,
            origin: "cli",
            originator: "Antigravity CLI",
            threadSource: "antigravity-hooks",
            processName: "agy"
        )

        XCTAssertEqual(profile?.id, "antigravity")
        XCTAssertEqual(profile?.displayName, "Antigravity CLI")
        XCTAssertEqual(profile?.brand, .gemini)

        let clientInfo = SessionClientInfo(
            kind: .custom,
            profileID: "antigravity",
            name: "Antigravity CLI",
            origin: "cli",
            originator: "Antigravity CLI",
            threadSource: "antigravity-hooks"
        )

        XCTAssertTrue(clientInfo.isGeminiClient)
        XCTAssertTrue(clientInfo.prefersHookMessageAsLastMessageFallback)
        XCTAssertEqual(clientInfo.badgeLabel(for: .gemini), "Antigravity CLI")
        XCTAssertEqual(MascotKind(clientInfo: clientInfo, provider: .gemini), .gemini)
    }

    func testDesktopNavigationRequiresLocalDesktopOwnership() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let conversation = "f98d05a2-59cf-4426-8bc5-d63c10bc8f42"
        func createDatabase(in client: String) throws {
            let directory = home.appendingPathComponent(".gemini/\(client)/conversations")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: directory.appendingPathComponent("\(conversation).db"))
        }
        let client = SessionClientInfo(kind: .custom, profileID: "antigravity", threadSource: "antigravity-hooks")
        var session = SessionState(sessionId: conversation, cwd: "/workspace", provider: .gemini, clientInfo: client)

        XCTAssertFalse(SessionLauncher.shouldActivateAntigravityDesktop(for: session, home: home))
        try createDatabase(in: "antigravity")
        XCTAssertTrue(SessionLauncher.shouldActivateAntigravityDesktop(for: session, home: home))

        session.tty = "/dev/ttys001"
        XCTAssertFalse(SessionLauncher.shouldActivateAntigravityDesktop(for: session, home: home))
        session.tty = nil
        session.clientInfo.remoteHost = "example.test"
        XCTAssertFalse(SessionLauncher.shouldActivateAntigravityDesktop(for: session, home: home))
        session.clientInfo = client

        try createDatabase(in: "antigravity-cli")
        XCTAssertFalse(SessionLauncher.shouldActivateAntigravityDesktop(for: session, home: home))
    }

    func testConversationLinkMatchesOnlyLocalDesktopConversationRoutes() throws {
        let conversation = try XCTUnwrap(UUID(uuidString: "f98d05a2-59cf-4426-8bc5-d63c10bc8f42"))
        let path = "/c/\(conversation.uuidString.lowercased())"
        let origin = "https://127.0.0.1:46123"
        for url in [origin + path, origin + "/#" + path + "?project=example"] {
            let actual = AntigravityConversationNavigator.conversationID(in: try XCTUnwrap(URL(string: url)))
            XCTAssertEqual(actual, conversation)
        }
        for url in ["https://example.test" + path, origin + path + "/other", origin + "/?next=" + path,
                    origin + "/c/not-an-id", "https://name@127.0.0.1:46123" + path] {
            XCTAssertNil(AntigravityConversationNavigator.conversationID(in: try XCTUnwrap(URL(string: url))))
        }

        let other = try XCTUnwrap(UUID(uuidString: "5f1b0b34-749b-4f7a-b396-d51ebcc98fae"))
        let split = try XCTUnwrap(URL(string: origin + path + "?focused=\(other.uuidString.lowercased())"))
        XCTAssertEqual(AntigravityConversationNavigator.conversationID(in: split), conversation)
        XCTAssertEqual(AntigravityConversationNavigator.focusedConversationID(in: split), other)
    }

    func testConversationSearchUsesOnlyUniqueLocalTitles() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent(".gemini/antigravity")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("conversation_summaries.db").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        let first = try XCTUnwrap(UUID(uuidString: "f98d05a2-59cf-4426-8bc5-d63c10bc8f42"))
        let second = try XCTUnwrap(UUID(uuidString: "5f1b0b34-749b-4f7a-b396-d51ebcc98fae"))
        let create = """
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT);
            INSERT INTO conversation_summaries VALUES ('\(first.uuidString.lowercased())', ' Example chat ');
            """
        XCTAssertEqual(sqlite3_exec(database, create, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(AntigravityConversationNavigator.uniqueTitle(for: first, home: home), "Example chat")
        XCTAssertNil(AntigravityConversationNavigator.uniqueTitle(for: second, home: home))
        let duplicate = "INSERT INTO conversation_summaries VALUES ('\(second.uuidString.lowercased())', 'example chat');"
        XCTAssertEqual(sqlite3_exec(database, duplicate, nil, nil, nil), SQLITE_OK)
        XCTAssertNil(AntigravityConversationNavigator.uniqueTitle(for: first, home: home))
    }
}

import Foundation

#if !APP_STORE
import ApplicationServices
import SQLite3
#endif

enum AntigravityConversationNavigator {
    /// Electron exposes sidebar links and the current web area at the local hub URL.
    nonisolated static func conversationID(in url: URL) -> UUID? {
        guard url.scheme == "https", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil else { return nil }
        let route = url.fragment.flatMap(URLComponents.init(string:))
        let path = route?.path.hasPrefix("/c/") == true ? route?.path ?? url.path : url.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].isEmpty, parts[1] == "c" else { return nil }
        return UUID(uuidString: String(parts[2]))
    }

    nonisolated static func focusedConversationID(in url: URL) -> UUID? {
        guard let conversationID = conversationID(in: url) else { return nil }
        let fragments = url.fragment.flatMap(URLComponents.init(string:))
        let route = fragments?.path.hasPrefix("/c/") == true ? fragments : URLComponents(url: url, resolvingAgainstBaseURL: false)
        return route?.queryItems?.first(where: { $0.name == "focused" })?.value
            .flatMap(UUID.init(uuidString:)) ?? conversationID
    }

    nonisolated static func open(_ conversationID: UUID, processIdentifier: pid_t) async -> Bool {
#if APP_STORE
        return false
#else
        guard AXIsProcessTrusted() else { return false }
        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        let accessibilityKey = "AXManualAccessibility"
        let accessibilityEnabled: Bool? = attribute(application, accessibilityKey)
        let enabledForNavigation = accessibilityEnabled != true && AXUIElementSetAttributeValue(
            application, accessibilityKey as CFString, kCFBooleanTrue
        ) == .success
        defer {
            if enabledForNavigation {
                _ = AXUIElementSetAttributeValue(application, accessibilityKey as CFString, kCFBooleanFalse)
            }
        }
        let deadline = ContinuousClock.now + .seconds(4)
        var openedSidebar = false
        var triedSidebarLink = false
        var attemptsWithWindows = 0

        while !Task.isCancelled, ContinuousClock.now < deadline {
            let windows: [AXUIElement] = attribute(application, kAXWindowsAttribute) ?? []
            var sidebarToggle: AXUIElement?
            var searchButton: (window: AXUIElement, button: AXUIElement)?
            for window in windows {
                let result = scan(window, conversationID: conversationID, deadline: deadline, allowLinks: !triedSidebarLink)
                switch result {
                case .active:
                    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    return true
                case .link(let link):
                    triedSidebarLink = true
                    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    if AXUIElementPerformAction(link, kAXPressAction as CFString) == .success,
                       await waitForConversation(conversationID, in: window) {
                        return true
                    }
                case .sidebarToggle(let toggle):
                    sidebarToggle = sidebarToggle ?? toggle
                case .searchButton(let button):
                    searchButton = searchButton ?? (window, button)
                case .missing:
                    break
                }
            }

            if !openedSidebar, let sidebarToggle,
               AXUIElementPerformAction(sidebarToggle, kAXPressAction as CFString) == .success {
                openedSidebar = true
            } else if !windows.isEmpty {
                attemptsWithWindows += 1
                if attemptsWithWindows >= 3, let searchButton {
                    return await searchForConversation(conversationID, application: application,
                                                       window: searchButton.window, button: searchButton.button)
                }
                if attemptsWithWindows >= 5 { return false }
            }

            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
#endif
    }

#if !APP_STORE
    private enum Match {
        case active
        case link(AXUIElement)
        case sidebarToggle(AXUIElement)
        case searchButton(AXUIElement)
        case missing
    }

    private nonisolated static func scan(
        _ window: AXUIElement,
        conversationID: UUID,
        deadline: ContinuousClock.Instant,
        allowLinks: Bool = true,
        verifyOnly: Bool = false
    ) -> Match {
        let keys = [kAXRoleAttribute, kAXURLAttribute, kAXChildrenAttribute] as CFArray
        let limit = 650
        var nodes = [window]
        var index = 0
        var sidebarToggle: AXUIElement?
        var searchButton: AXUIElement?

        while index < nodes.count, !Task.isCancelled, ContinuousClock.now < deadline {
            let node = nodes[index]
            index += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, keys, [], &values) == .success,
                  let fields = values as? [Any], fields.count == 3 else { continue }

            let role = fields[0] as? String
            let url = fields[1] as? URL ?? (fields[1] as? String).flatMap(URL.init(string:))
            if let url {
                if role == "AXWebArea", focusedConversationID(in: url) == conversationID { return .active }
                if allowLinks, !verifyOnly, role == "AXLink", Self.conversationID(in: url) == conversationID {
                    return .link(node)
                }
            }

            if !verifyOnly, role == kAXButtonRole, sidebarToggle == nil || searchButton == nil {
                let label = elementLabel(node)
                if sidebarToggle == nil, ["toggle sidebar", "切换侧栏", "切换侧边栏"].contains(label),
                   attribute(node, kAXExpandedAttribute) == false { sidebarToggle = node }
                if searchButton == nil, ["search conversations", "搜索会话", "搜索对话"].contains(label) {
                    searchButton = node
                }
            }

            if let children = fields[2] as? [AXUIElement] {
                nodes.append(contentsOf: children.prefix(limit - nodes.count))
            }
        }
        return sidebarToggle.map(Match.sidebarToggle) ?? searchButton.map(Match.searchButton) ?? .missing
    }

    private nonisolated static func waitForConversation(_ id: UUID, in window: AXUIElement) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if case .active = scan(window, conversationID: id, deadline: deadline, verifyOnly: true) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private nonisolated static func searchForConversation(
        _ id: UUID, application: AXUIElement, window: AXUIElement, button: AXUIElement
    ) async -> Bool {
        guard let title = uniqueTitle(for: id) else { return false }
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { return false }

        let deadline = ContinuousClock.now + .seconds(2)
        var picker: AXUIElement?
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let field: AXUIElement = attribute(application, kAXFocusedUIElementAttribute),
               let dialog = conversationPicker(containing: field),
               AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, title as CFString) == .success {
                picker = dialog
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard let picker else { return false }
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let matches = pickerResults(in: picker, titled: title, deadline: deadline)
            if matches.count > 1 { return false }
            if let result = matches.first,
               AXUIElementPerformAction(result, kAXPressAction as CFString) == .success {
                return await waitForConversation(id, in: window)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private nonisolated static func conversationPicker(containing field: AXUIElement) -> AXUIElement? {
        let role: String? = attribute(field, kAXRoleAttribute)
        guard role == kAXTextFieldRole || role == kAXComboBoxRole else { return nil }
        var node = field
        for _ in 0..<10 {
            let subrole: String? = attribute(node, kAXSubroleAttribute)
            let role: String? = attribute(node, kAXRoleAttribute)
            if role == "AXDialog" || subrole == "AXApplicationDialog" { return node }
            guard role != kAXWindowRole, let parent: AXUIElement = attribute(node, kAXParentAttribute) else { break }
            node = parent
        }
        return nil
    }

    private nonisolated static func pickerResults(
        in element: AXUIElement, titled title: String, deadline: ContinuousClock.Instant
    ) -> [AXUIElement] {
        var queue: [(AXUIElement, AXUIElement?, Bool)] = [(element, nil, false)]
        var index = 0
        var matches: [AXUIElement] = []
        while index < queue.count, matches.count < 2, !Task.isCancelled, ContinuousClock.now < deadline {
            let (node, parentResult, parentIsInList) = queue[index]
            index += 1
            let role: String? = attribute(node, kAXRoleAttribute)
            let isResult = ["AXListBoxOption", "AXRow", "AXCell"].contains(role ?? "")
            let isInList = parentIsInList || role == kAXListRole || role == kAXTableRole
            let result = isResult ? node : parentResult ?? (isInList && role == kAXStaticTextRole ? node : nil)
            if let result, !matches.contains(where: { CFEqual($0, result) }) {
                let value: String? = attribute(node, kAXValueAttribute)
                if value == title || elementLabel(node) == title.lowercased() {
                    var actions: CFArray?
                    if AXUIElementCopyActionNames(result, &actions) == .success,
                       (actions as? [String])?.contains(kAXPressAction) == true { matches.append(result) }
                }
            }
            let children: [AXUIElement] = attribute(node, kAXChildrenAttribute) ?? []
            let nextParent = isResult ? node : parentResult
            queue.append(contentsOf: children.prefix(200 - queue.count).map { ($0, nextParent, isInList) })
        }
        return matches
    }

    nonisolated static func uniqueTitle(
        for id: UUID,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let path = home.appendingPathComponent(".gemini/antigravity/conversation_summaries.db").path
        var database: OpaquePointer?
        let status = sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close(database) }
        guard status == SQLITE_OK, let database else { return nil }
        sqlite3_busy_timeout(database, 100)
        let query = """
            SELECT trim(target.title) FROM conversation_summaries AS target
            WHERE target.conversation_id = ? AND length(trim(target.title)) BETWEEN 1 AND 180
              AND NOT EXISTS (
                SELECT 1 FROM conversation_summaries AS other
                WHERE other.conversation_id <> target.conversation_id
                  AND trim(other.title) = trim(target.title) COLLATE NOCASE
              )
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        let key = id.uuidString.lowercased()
        return key.withCString { identifier in
            guard sqlite3_bind_text(statement, 1, identifier, -1, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW,
                  let text = sqlite3_column_text(statement, 0) else { return nil }
            let title = String(cString: text)
            return title.rangeOfCharacter(from: .controlCharacters) == nil ? title : nil
        }
    }

    private nonisolated static func elementLabel(_ node: AXUIElement) -> String {
        let title: String? = attribute(node, kAXTitleAttribute)
        let description: String? = attribute(node, kAXDescriptionAttribute)
        return (description?.isEmpty == false ? description : title)?.lowercased() ?? ""
    }

    private nonisolated static func attribute<T>(_ node: AXUIElement, _ key: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value as? T
    }
#endif
}

import Foundation

#if !APP_STORE
import ApplicationServices
#endif

enum AntigravityConversationNavigator {
    /// Electron exposes sidebar links and the current web area at the local hub URL.
    nonisolated static func conversationID(in url: URL) -> UUID? {
        guard url.scheme == "https", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil else { return nil }
        let route = url.fragment.flatMap { URLComponents(string: $0)?.path } ?? url.path
        let parts = route.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].isEmpty, parts[1] == "c" else { return nil }
        return UUID(uuidString: String(parts[2]))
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
        var attemptsWithWindows = 0

        while !Task.isCancelled, ContinuousClock.now < deadline {
            let windows: [AXUIElement] = attribute(application, kAXWindowsAttribute) ?? []
            var sidebarToggle: AXUIElement?
            for window in windows {
                let result = scan(window, conversationID: conversationID, deadline: deadline)
                switch result {
                case .active:
                    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    return true
                case .link(let link):
                    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    return AXUIElementPerformAction(link, kAXPressAction as CFString) == .success
                case .sidebarToggle(let toggle):
                    sidebarToggle = sidebarToggle ?? toggle
                case .missing:
                    break
                }
            }

            if !openedSidebar, let sidebarToggle,
               AXUIElementPerformAction(sidebarToggle, kAXPressAction as CFString) == .success {
                openedSidebar = true
            } else if !openedSidebar, !windows.isEmpty {
                // Electron may still be building the web accessibility tree.
                attemptsWithWindows += 1
                if attemptsWithWindows == 3 { return false }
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
        case missing
    }

    private nonisolated static func scan(
        _ window: AXUIElement,
        conversationID: UUID,
        deadline: ContinuousClock.Instant
    ) -> Match {
        let keys = [kAXRoleAttribute, kAXURLAttribute, kAXChildrenAttribute] as CFArray
        let limit = 650
        var nodes = [window]
        var index = 0
        var sidebarToggle: AXUIElement?

        while index < nodes.count, !Task.isCancelled, ContinuousClock.now < deadline {
            let node = nodes[index]
            index += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, keys, [], &values) == .success,
                  let fields = values as? [Any], fields.count == 3 else { continue }

            let role = fields[0] as? String
            let url = fields[1] as? URL ?? (fields[1] as? String).flatMap(URL.init(string:))
            if let url, Self.conversationID(in: url) == conversationID {
                if role == "AXWebArea" { return .active }
                if role == "AXLink" { return .link(node) }
            }

            if sidebarToggle == nil, role == kAXButtonRole,
               attribute(node, kAXExpandedAttribute) == false,
               isSidebarToggle(node) {
                sidebarToggle = node
            }

            if let children = fields[2] as? [AXUIElement] {
                nodes.append(contentsOf: children.prefix(limit - nodes.count))
            }
        }
        return sidebarToggle.map(Match.sidebarToggle) ?? .missing
    }

    private nonisolated static func isSidebarToggle(_ node: AXUIElement) -> Bool {
        let labels: Set<String> = ["toggle sidebar", "切换侧栏", "切换侧边栏"]
        let title: String? = attribute(node, kAXTitleAttribute)
        let description: String? = attribute(node, kAXDescriptionAttribute)
        return labels.contains(title?.lowercased() ?? "") || labels.contains(description?.lowercased() ?? "")
    }

    private nonisolated static func attribute<T>(_ node: AXUIElement, _ key: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value as? T
    }
#endif
}

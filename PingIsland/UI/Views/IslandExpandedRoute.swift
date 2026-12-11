import Foundation

enum IslandExpandedSurface: Equatable {
    case docked
    case floating
}

enum IslandExpandedTrigger: Equatable {
    case click
    case hover
    case notification
    case pinnedList
}

enum IslandExpandedRoute: Equatable {
    case sessionList
    case hoverDashboard
    case attentionNotification(SessionState)
    case completionNotification(SessionCompletionNotification)
    case chat(SessionState)
}

enum IslandExpandedRouteResolver {
    nonisolated static func resolve(
        surface: IslandExpandedSurface,
        trigger: IslandExpandedTrigger,
        contentType: NotchContentType,
        sessions: [SessionState],
        activeCompletionNotification: SessionCompletionNotification? = nil,
        now: Date = Date()
    ) -> IslandExpandedRoute {
        switch trigger {
        case .notification:
            if let session = highestPriorityAttentionSession(from: sessions, now: now) {
                return .attentionNotification(session)
            }
            if let activeCompletionNotification {
                return .completionNotification(activeCompletionNotification)
            }
        case .click, .hover, .pinnedList:
            break
        }

        if case .chat(let session) = contentType {
            return .chat(session)
        }

        switch (surface, trigger) {
        case (.docked, .notification):
            if let session = highestPriorityAttentionSession(from: sessions, now: now) {
                return .attentionNotification(session)
            }
            if let activeCompletionNotification {
                return .completionNotification(activeCompletionNotification)
            }
            return .sessionList
        case (.docked, .hover), (.floating, .hover):
            if let session = highestPriorityAttentionSession(from: sessions, now: now) {
                return .attentionNotification(session)
            }
            return .hoverDashboard
        case (.floating, .notification):
            if let session = highestPriorityAttentionSession(from: sessions, now: now) {
                return .attentionNotification(session)
            }
            if let activeCompletionNotification {
                return .completionNotification(activeCompletionNotification)
            }
            return .hoverDashboard
        case (_, .click):
            // Explicit list access stays available while a prompt is pending.
            // The list retains its approval/question controls and attention order.
            return .sessionList
        case (_, .pinnedList):
            return .sessionList
        }
    }

    nonisolated static func orderedSessions(from sessions: [SessionState]) -> [SessionState] {
        sessions.sorted { $0.shouldSortBeforeInQueue($1) }
    }

    nonisolated static func activePreviewSessions(
        from sessions: [SessionState],
        now: Date = Date()
    ) -> [SessionState] {
        let candidates = sessions.filter {
            $0.connectionState == .connected && !$0.hasExpiredPromptPresentation(at: now) && (
                $0.phase.isActive || $0.needsPromptNotification
                    || $0.phase == .waitingForInput || $0.isRecentlyCompleted
            )
        }
        return orderedSessions(from: candidates)
    }

    nonisolated static func highestPriorityAttentionSession(
        from sessions: [SessionState],
        now: Date = Date()
    ) -> SessionState? {
        sessions
            .filter { $0.needsPromptNotification && !$0.hasExpiredPromptPresentation(at: now) }
            .min { lhs, rhs in
                if attentionSort(lhs, rhs) { return true }
                if attentionSort(rhs, lhs) { return false }
                return lhs.shouldSortBeforeInQueue(rhs)
            }
    }

    nonisolated private static func attentionSort(_ lhs: SessionState, _ rhs: SessionState) -> Bool {
        let lhsDate = lhs.attentionRequestedAt ?? lhs.lastUserMessageDate ?? lhs.lastActivity
        let rhsDate = rhs.attentionRequestedAt ?? rhs.lastUserMessageDate ?? rhs.lastActivity
        return lhsDate > rhsDate
    }
}

import Foundation

public enum SessionSource: String, Codable, Sendable {
    case app
    case cli
    case ide
    case unknown

    public static func detect(transcriptPath: String?, artifactDirectoryPath: String?) -> SessionSource {
        let probe = (transcriptPath ?? "") + "|" + (artifactDirectoryPath ?? "")
        if probe.contains("/antigravity-cli/") {
            return .cli
        }
        if probe.contains("/antigravity-ide/") {
            return .ide
        }
        if probe.contains("/antigravity/") {
            return .app
        }
        return .unknown
    }

    public var label: String {
        switch self {
        case .app: return "App"
        case .cli: return "CLI"
        case .ide: return "IDE"
        case .unknown: return "AGY"
        }
    }
}

public enum TaskPhase: String, Codable, Sendable {
    case waiting
    case running
    case idle

    public var sortPriority: Int {
        switch self {
        case .waiting: return 0
        case .running: return 1
        case .idle: return 2
        }
    }
}

/// Display-layer 4-state model. Persisted JSON keeps 3-state `TaskPhase` for backward/rollback compatibility.
public enum DisplayPhase: String, Codable, Sendable {
    case waiting
    case running
    case background
    case idle

    public var sortPriority: Int {
        switch self {
        case .waiting: return 0
        case .running: return 1
        case .background: return 2
        case .idle: return 3
        }
    }

    public var taskPhase: TaskPhase {
        switch self {
        case .waiting: return .waiting
        case .running, .background: return .running
        case .idle: return .idle
        }
    }
}

public enum TimingConfidence: String, Codable, Sendable {
    case exact
    case observed
    case unknown
}

public enum BadgeStyle: String, Codable, Sendable {
    case pill
    case compact
}

public enum HUDDockMode: String, Codable, Sendable {
    case followAntigravity
    case customPosition
}

public struct PendingTool: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var preview: String
    public var startedAt: TimeInterval
    /// Threshold in seconds before an uncompleted tool call is promoted to `.waiting`.
    /// `nil` means never auto-promote; `0` means immediate `.waiting`.
    public var approvalThresholdSeconds: Double?

    public var isImmediateWaiting: Bool {
        (approvalThresholdSeconds ?? .infinity) <= 0.0
    }

    public init(
        id: String,
        name: String,
        preview: String,
        startedAt: TimeInterval,
        approvalThresholdSeconds: Double?
    ) {
        self.id = id
        self.name = name
        self.preview = preview
        self.startedAt = startedAt
        self.approvalThresholdSeconds = approvalThresholdSeconds
    }
}

public struct SessionRecord: Codable, Sendable, Equatable {
    public var conversationId: String
    public var source: SessionSource
    public var projectName: String
    public var cwd: String
    public var title: String
    public var lastUserInput: String
    public var modelName: String
    public var transcriptPath: String?
    public var hostPid: Int32?
    public var phase: TaskPhase
    public var statusDetail: String
    public var pendingTools: [PendingTool]
    public var startedAt: TimeInterval
    public var updatedAt: TimeInterval
    public var finishedAt: TimeInterval?
    public var terminationReason: String?
    /// Optional backward-compatible fields for 3-source reconciliation & phase timing.
    public var lastStopFullyIdle: Bool?
    public var turnStartedAt: TimeInterval?
    public var phaseChangedAt: TimeInterval?
    public var revision: UInt64?

    public init(
        conversationId: String,
        source: SessionSource = .unknown,
        projectName: String = "",
        cwd: String = "",
        title: String = "",
        lastUserInput: String = "",
        modelName: String = "",
        transcriptPath: String? = nil,
        hostPid: Int32? = nil,
        phase: TaskPhase = .idle,
        statusDetail: String = "",
        pendingTools: [PendingTool] = [],
        startedAt: TimeInterval = 0,
        updatedAt: TimeInterval = 0,
        finishedAt: TimeInterval? = nil,
        terminationReason: String? = nil,
        lastStopFullyIdle: Bool? = nil,
        turnStartedAt: TimeInterval? = nil,
        phaseChangedAt: TimeInterval? = nil,
        revision: UInt64? = nil
    ) {
        self.conversationId = conversationId
        self.source = source
        self.projectName = projectName
        self.cwd = cwd
        self.title = title
        self.lastUserInput = lastUserInput
        self.modelName = modelName
        self.transcriptPath = transcriptPath
        self.hostPid = hostPid
        self.phase = phase
        self.statusDetail = statusDetail
        self.pendingTools = pendingTools
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
        self.terminationReason = terminationReason
        self.lastStopFullyIdle = lastStopFullyIdle
        self.turnStartedAt = turnStartedAt
        self.phaseChangedAt = phaseChangedAt
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case conversationId, source, projectName, cwd, title, lastUserInput, modelName
        case transcriptPath, hostPid, phase, statusDetail, pendingTools
        case startedAt, updatedAt, finishedAt, terminationReason
        case lastStopFullyIdle, turnStartedAt, phaseChangedAt, revision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.conversationId = try c.decode(String.self, forKey: .conversationId)
        self.source = try c.decodeIfPresent(SessionSource.self, forKey: .source) ?? .unknown
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        self.cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.lastUserInput = try c.decodeIfPresent(String.self, forKey: .lastUserInput) ?? ""
        self.modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? ""
        self.transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
        self.hostPid = try c.decodeIfPresent(Int32.self, forKey: .hostPid)
        self.phase = try c.decodeIfPresent(TaskPhase.self, forKey: .phase) ?? .idle
        self.statusDetail = try c.decodeIfPresent(String.self, forKey: .statusDetail) ?? ""
        self.pendingTools = try c.decodeIfPresent([PendingTool].self, forKey: .pendingTools) ?? []
        self.startedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .startedAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .updatedAt) ?? 0
        self.finishedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .finishedAt)
        self.terminationReason = try c.decodeIfPresent(String.self, forKey: .terminationReason)
        self.lastStopFullyIdle = try c.decodeIfPresent(Bool.self, forKey: .lastStopFullyIdle)
        self.turnStartedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .turnStartedAt)
        self.phaseChangedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .phaseChangedAt)
        self.revision = try c.decodeIfPresent(UInt64.self, forKey: .revision)
    }
}

public struct LSConversationEntry: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var summary: String
    public var projectId: String
    public var runState: String
    public var updateTime: TimeInterval?

    public init(
        id: String,
        title: String,
        summary: String,
        projectId: String,
        runState: String,
        updateTime: TimeInterval?
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.projectId = projectId
        self.runState = runState
        self.updateTime = updateTime
    }
}

public struct LSSnapshot: Codable, Sendable, Equatable {
    public var capturedAt: TimeInterval
    public var conversations: [LSConversationEntry]

    public init(capturedAt: TimeInterval, conversations: [LSConversationEntry]) {
        self.capturedAt = capturedAt
        self.conversations = conversations
    }
}

public struct MonitorConfig: Codable, Sendable, Equatable {
    public var badgeStyle: BadgeStyle
    public var runningStaleTimeoutSeconds: Double
    public var waitingStaleTimeoutSeconds: Double
    public var recentCompletedRetentionSeconds: Double
    public var hudEnabled: Bool
    public var hudCollapsed: Bool
    public var hudDockMode: HUDDockMode
    public var hudCustomX: Double?
    public var hudCustomY: Double?
    public var rowOverlayEnabled: Bool
    public var showCliInHUD: Bool

    public static let `default` = MonitorConfig(
        badgeStyle: .pill,
        runningStaleTimeoutSeconds: 30 * 60,
        waitingStaleTimeoutSeconds: 60 * 60,
        recentCompletedRetentionSeconds: 15 * 60,
        hudEnabled: true,
        hudCollapsed: false,
        hudDockMode: .followAntigravity,
        hudCustomX: nil,
        hudCustomY: nil,
        rowOverlayEnabled: true,
        showCliInHUD: false
    )

    public init(
        badgeStyle: BadgeStyle = .pill,
        runningStaleTimeoutSeconds: Double = 30 * 60,
        waitingStaleTimeoutSeconds: Double = 60 * 60,
        recentCompletedRetentionSeconds: Double = 15 * 60,
        hudEnabled: Bool = true,
        hudCollapsed: Bool = false,
        hudDockMode: HUDDockMode = .followAntigravity,
        hudCustomX: Double? = nil,
        hudCustomY: Double? = nil,
        rowOverlayEnabled: Bool = true,
        showCliInHUD: Bool = false
    ) {
        self.badgeStyle = badgeStyle
        self.runningStaleTimeoutSeconds = runningStaleTimeoutSeconds
        self.waitingStaleTimeoutSeconds = waitingStaleTimeoutSeconds
        self.recentCompletedRetentionSeconds = recentCompletedRetentionSeconds
        self.hudEnabled = hudEnabled
        self.hudCollapsed = hudCollapsed
        self.hudDockMode = hudDockMode
        self.hudCustomX = hudCustomX
        self.hudCustomY = hudCustomY
        self.rowOverlayEnabled = rowOverlayEnabled
        self.showCliInHUD = showCliInHUD
    }

    private enum CodingKeys: String, CodingKey {
        case badgeStyle
        case runningStaleTimeoutSeconds
        case waitingStaleTimeoutSeconds
        case recentCompletedRetentionSeconds
        case hudEnabled
        case hudCollapsed
        case hudDockMode
        case hudCustomX
        case hudCustomY
        case rowOverlayEnabled
        case showCliInHUD
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.badgeStyle = try c.decodeIfPresent(BadgeStyle.self, forKey: .badgeStyle) ?? .pill
        self.runningStaleTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .runningStaleTimeoutSeconds) ?? (30 * 60)
        self.waitingStaleTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .waitingStaleTimeoutSeconds) ?? (60 * 60)
        self.recentCompletedRetentionSeconds = try c.decodeIfPresent(Double.self, forKey: .recentCompletedRetentionSeconds) ?? (15 * 60)
        self.hudEnabled = try c.decodeIfPresent(Bool.self, forKey: .hudEnabled) ?? true
        self.hudCollapsed = try c.decodeIfPresent(Bool.self, forKey: .hudCollapsed) ?? false
        self.hudDockMode = try c.decodeIfPresent(HUDDockMode.self, forKey: .hudDockMode) ?? .followAntigravity
        self.hudCustomX = try c.decodeIfPresent(Double.self, forKey: .hudCustomX)
        self.hudCustomY = try c.decodeIfPresent(Double.self, forKey: .hudCustomY)
        self.rowOverlayEnabled = try c.decodeIfPresent(Bool.self, forKey: .rowOverlayEnabled) ?? true
        self.showCliInHUD = try c.decodeIfPresent(Bool.self, forKey: .showCliInHUD) ?? false
    }
}

public struct ResolvedSession: Codable, Sendable, Equatable {
    public var conversationId: String
    public var source: SessionSource
    public var projectName: String
    public var displayTitle: String
    public var matchTitle: String
    public var phase: TaskPhase
    public var displayPhase: DisplayPhase
    public var detail: String
    public var startedAt: TimeInterval
    public var phaseStartedAt: TimeInterval?
    public var timingConfidence: TimingConfidence
    public var updatedAt: TimeInterval
    public var finishedAt: TimeInterval?
    public var isFromLSSnapshotOnly: Bool
    public var isSubagent: Bool
    public var waitingSignature: String

    public init(
        conversationId: String,
        source: SessionSource,
        projectName: String,
        displayTitle: String,
        phase: TaskPhase,
        detail: String,
        startedAt: TimeInterval,
        updatedAt: TimeInterval,
        finishedAt: TimeInterval?,
        isFromLSSnapshotOnly: Bool = false,
        displayPhase: DisplayPhase? = nil,
        matchTitle: String? = nil,
        phaseStartedAt: TimeInterval? = nil,
        timingConfidence: TimingConfidence = .exact,
        isSubagent: Bool = false,
        waitingSignature: String = ""
    ) {
        self.conversationId = conversationId
        self.source = source
        self.projectName = projectName
        self.displayTitle = displayTitle
        self.matchTitle = matchTitle ?? displayTitle
        self.phase = phase
        if let dp = displayPhase {
            self.displayPhase = dp
        } else {
            switch phase {
            case .waiting: self.displayPhase = .waiting
            case .running: self.displayPhase = .running
            case .idle: self.displayPhase = .idle
            }
        }
        self.detail = detail
        self.startedAt = startedAt
        self.phaseStartedAt = phaseStartedAt ?? (startedAt > 0 ? startedAt : nil)
        self.timingConfidence = timingConfidence
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
        self.isFromLSSnapshotOnly = isFromLSSnapshotOnly
        self.isSubagent = isSubagent
        self.waitingSignature = waitingSignature
    }

    public var waitingKey: String {
        "\(conversationId)|\(waitingSignature)"
    }
}

public struct MonitorSummary: Codable, Sendable, Equatable {
    public var generatedAt: TimeInterval
    public var waitingCount: Int
    /// Total active non-waiting App sessions (foreground running + background) for backward compatibility.
    public var runningCount: Int
    public var foregroundRunningCount: Int
    public var backgroundCount: Int
    public var cliCount: Int
    public var waitingSessions: [ResolvedSession]
    public var runningSessions: [ResolvedSession]
    public var backgroundSessions: [ResolvedSession]
    public var cliSessions: [ResolvedSession]
    public var recentCompletedSessions: [ResolvedSession]
    public var globalWaitingKeys: Set<String>

    public init(
        generatedAt: TimeInterval,
        waitingSessions: [ResolvedSession],
        runningSessions: [ResolvedSession],
        recentCompletedSessions: [ResolvedSession],
        backgroundSessions: [ResolvedSession]? = nil,
        cliSessions: [ResolvedSession] = [],
        globalWaitingKeys: Set<String>? = nil
    ) {
        let resolvedBg = backgroundSessions ?? runningSessions.filter { $0.displayPhase == .background }
        self.generatedAt = generatedAt
        self.waitingSessions = waitingSessions
        self.runningSessions = runningSessions
        self.backgroundSessions = resolvedBg
        self.cliSessions = cliSessions
        self.recentCompletedSessions = recentCompletedSessions
        self.waitingCount = waitingSessions.count
        self.runningCount = runningSessions.count
        self.backgroundCount = resolvedBg.count
        self.foregroundRunningCount = max(0, runningSessions.count - resolvedBg.count)
        self.cliCount = cliSessions.count
        self.globalWaitingKeys = globalWaitingKeys ?? Set(waitingSessions.map(\.waitingKey))
    }

    public var foregroundRunningSessions: [ResolvedSession] {
        runningSessions.filter { $0.displayPhase != .background }
    }

    public var totalActiveCount: Int {
        waitingCount + runningCount
    }
}

public enum HookEvent: String, Sendable {
    case sessionStart = "SessionStart"
    case preInvocation = "PreInvocation"
    case postInvocation = "PostInvocation"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case stop = "Stop"

    public static func parse(_ raw: String) -> HookEvent? {
        if let exact = HookEvent(rawValue: raw) {
            return exact
        }
        switch raw.lowercased() {
        case "sessionstart", "session_start": return .sessionStart
        case "preinvocation", "pre_invocation": return .preInvocation
        case "postinvocation", "post_invocation": return .postInvocation
        case "pretooluse", "pre_tool_use": return .preToolUse
        case "posttooluse", "post_tool_use": return .postToolUse
        case "stop": return .stop
        default: return nil
        }
    }

    public var protoResponseJSON: String {
        switch self {
        case .preToolUse:
            return "{\"decision\":\"allow\"}"
        case .stop:
            return "{\"decision\":\"\"}"
        case .sessionStart, .preInvocation, .postInvocation, .postToolUse:
            return "{}"
        }
    }
}

public enum ToolClassifier {
    /// Tools that deterministically block waiting for user input/response.
    public static let immediateWaitingTools: Set<String> = [
        "ask_question",
        "ask_user",
        "ask_user_question",
        "notify_user",
        "request_user_input",
        "request_review",
        "confirm_action",
    ]

    /// Fast local file mutation tools: once approved they finish in milliseconds,
    /// so staying in-flight > 4s strongly indicates waiting on approval.
    public static let fastWriteApprovalTools: Set<String> = [
        "write_file",
        "edit_file",
        "write_to_file",
        "replace_file_content",
        "multi_replace_file_content",
        "delete_file",
    ]

    /// Shell execution tools whose sync wait window is bounded by WaitMsBeforeAsync (<=10s).
    public static let shellApprovalTools: Set<String> = [
        "run_command",
        "bash",
        "shell",
        "execute_command",
    ]

    public static func approvalThresholdSeconds(toolName: String, args: [String: Any]) -> Double? {
        let lowered = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if immediateWaitingTools.contains(lowered) {
            return 0.0
        }
        if fastWriteApprovalTools.contains(lowered) {
            return 4.0
        }
        if shellApprovalTools.contains(lowered) {
            let waitMs: Double
            if let num = args["WaitMsBeforeAsync"] as? NSNumber {
                waitMs = num.doubleValue
            } else if let str = args["WaitMsBeforeAsync"] as? String, let parsed = Double(str) {
                waitMs = parsed
            } else {
                waitMs = 10_000.0
            }
            let clampedSeconds = min(max(waitMs / 1000.0, 5.0), 10.0)
            return clampedSeconds + 4.0
        }
        return nil
    }

    public static func extractPreview(toolName: String, args: [String: Any]) -> String {
        let candidateKeys = ["CommandLine", "command", "Path", "path", "AbsolutePath", "toolSummary"]
        for key in candidateKeys {
            if let value = args[key] as? String {
                let cleaned = TextSanitizer.singleLineCompact(value, maxLength: 64)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return toolName
    }
}

public enum TextSanitizer {
    public static func sanitizeConversationId(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return nil }
        for scalar in trimmed.unicodeScalars {
            let ok = (scalar.value >= 48 && scalar.value <= 57)   // 0-9
                || (scalar.value >= 65 && scalar.value <= 90)     // A-Z
                || (scalar.value >= 97 && scalar.value <= 122)    // a-z
                || scalar == "-" || scalar == "_"
            if !ok {
                return nil
            }
        }
        return trimmed
    }

    public static func projectName(from cwd: String?, workspacePaths: [String]) -> String {
        let chosen = workspacePaths.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            ?? cwd
            ?? ""
        let trimmed = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "AGY" }
        let base = URL(fileURLWithPath: trimmed).lastPathComponent
        return base.isEmpty ? "AGY" : singleLineCompact(base, maxLength: 32)
    }

    public static func singleLineCompact(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength, maxLength > 1 else {
            return collapsed
        }
        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: maxLength - 1)
        return String(collapsed[..<endIndex]) + "…"
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        if clamped < 60 {
            return "\(clamped)s"
        }
        let minutes = clamped / 60
        let remSeconds = clamped % 60
        if minutes < 60 {
            return "\(minutes)m\(remSeconds)s"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return "\(hours)h\(remMinutes)m"
    }

    /// Compact duration for narrow sidebar pills (reduces width and visual churn).
    public static func formatCompactDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        if clamped < 60 {
            return "\(clamped)s"
        }
        let minutes = clamped / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours >= 24 {
            return "\(hours / 24)d+"
        }
        let remMinutes = minutes % 60
        return remMinutes == 0 ? "\(hours)h" : "\(hours)h\(remMinutes)m"
    }

    /// Extracts project basename from SQLite `workspace_uris` JSON array (e.g. `["file:///.../demo-app"]`).
    public static func projectName(fromWorkspaceURIsJSON raw: String?) -> String? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [String],
              let first = arr.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        let path: String
        if let url = URL(string: first), url.isFileURL {
            path = url.path
        } else {
            path = first
        }
        let base = URL(fileURLWithPath: path).lastPathComponent
        guard !base.isEmpty, base != "/" else { return nil }
        return singleLineCompact(base, maxLength: 32)
    }

    public static func parseRFC3339(_ value: String) -> TimeInterval? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: value) {
            return d.timeIntervalSince1970
        }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: value)?.timeIntervalSince1970
    }
}

import CoreGraphics
import Foundation

public struct SidebarRowAnchor: Sendable, Equatable {
    public var title: String
    public var cgFrame: CGRect
    public var titleFrame: CGRect?

    public init(title: String, cgFrame: CGRect, titleFrame: CGRect? = nil) {
        self.title = title
        self.cgFrame = cgFrame
        self.titleFrame = titleFrame
    }
}

public struct MatchedRowOverlay: Sendable, Equatable {
    public var session: ResolvedSession
    public var rowCGFrame: CGRect
    public var titleCGFrame: CGRect?

    public init(session: ResolvedSession, rowCGFrame: CGRect, titleCGFrame: CGRect? = nil) {
        self.session = session
        self.rowCGFrame = rowCGFrame
        self.titleCGFrame = titleCGFrame
    }
}

public enum SidebarOverlayMatcher {
    public static func normalizeTitle(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while s.hasSuffix("...") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while s.hasSuffix("…") {
            s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.split(whereSeparator: { $0 == " " }).joined(separator: " ")
    }

    /// Scores how well a session's display title matches a sidebar row's AX title.
    /// Higher is better; 0 means no match.
    public static func matchScore(sessionTitle: String, rowTitle: String) -> Int {
        let s = normalizeTitle(sessionTitle)
        let r = normalizeTitle(rowTitle)
        guard !s.isEmpty, !r.isEmpty else { return 0 }
        if s == r {
            return 1000 + min(s.count, 100)
        }
        if r.hasPrefix(s) && s.count >= 4 {
            return 700 + min(s.count, 100)
        }
        if s.hasPrefix(r) && r.count >= 4 {
            return 650 + min(r.count, 100)
        }
        if r.contains(s) && s.count >= 6 {
            return 400 + min(s.count, 100)
        }
        if s.contains(r) && r.count >= 6 {
            return 350 + min(r.count, 100)
        }
        return 0
    }

    /// Ambiguity-safe matching of eligible top-level App sessions against visible sidebar row anchors.
    /// - CLI and subagent sessions NEVER match App sidebar rows.
    /// - Matches against untruncated `session.matchTitle`.
    /// - Pass 1 binds unique exact matches (skips ties).
    /// - Pass 2 binds unique highest-scoring prefix/contains matches (skips ambiguous ties so we never overlay the wrong row).
    public static func match(
        summary: MonitorSummary,
        rows: [SidebarRowAnchor]
    ) -> (matched: [MatchedRowOverlay], unmatched: [ResolvedSession]) {
        let active = (summary.waitingSessions + summary.runningSessions)
            .filter { !$0.isSubagent && $0.source != .cli }
        guard !active.isEmpty, !rows.isEmpty else {
            return ([], active)
        }

        var usedSessionIndices = Set<Int>()
        var usedRowIndices = Set<Int>()
        var matched: [MatchedRowOverlay] = []

        // Pass 1: Exact normalized title matches (only if globally unique for both session and row).
        var exactBySession: [Int: [Int]] = [:]
        var exactByRow: [Int: [Int]] = [:]
        for (sIdx, session) in active.enumerated() {
            let sNorm = normalizeTitle(session.matchTitle)
            guard !sNorm.isEmpty else { continue }
            for (rIdx, row) in rows.enumerated() {
                let rNorm = normalizeTitle(row.title)
                if sNorm == rNorm {
                    exactBySession[sIdx, default: []].append(rIdx)
                    exactByRow[rIdx, default: []].append(sIdx)
                }
            }
        }
        for (sIdx, rList) in exactBySession where rList.count == 1 {
            let rIdx = rList[0]
            guard exactByRow[rIdx]?.count == 1 else { continue }
            usedSessionIndices.insert(sIdx)
            usedRowIndices.insert(rIdx)
            matched.append(MatchedRowOverlay(
                session: active[sIdx],
                rowCGFrame: rows[rIdx].cgFrame,
                titleCGFrame: rows[rIdx].titleFrame
            ))
        }

        // Pass 2: Ambiguity-safe prefix/contains matching on remaining sessions & rows.
        // Skip any session or row that has tied top candidates to prevent mis-overlaying.
        var candidatePairs: [(sIdx: Int, rIdx: Int, score: Int)] = []
        var bestScoreForSession: [Int: Int] = [:]
        var bestCountForSession: [Int: Int] = [:]
        var bestScoreForRow: [Int: Int] = [:]
        var bestCountForRow: [Int: Int] = [:]

        for (sIdx, session) in active.enumerated() where !usedSessionIndices.contains(sIdx) {
            for (rIdx, row) in rows.enumerated() where !usedRowIndices.contains(rIdx) {
                let score = matchScore(sessionTitle: session.matchTitle, rowTitle: row.title)
                guard score > 0 else { continue }
                candidatePairs.append((sIdx, rIdx, score))

                if score > (bestScoreForSession[sIdx] ?? 0) {
                    bestScoreForSession[sIdx] = score
                    bestCountForSession[sIdx] = 1
                } else if score == bestScoreForSession[sIdx] {
                    bestCountForSession[sIdx, default: 0] += 1
                }

                if score > (bestScoreForRow[rIdx] ?? 0) {
                    bestScoreForRow[rIdx] = score
                    bestCountForRow[rIdx] = 1
                } else if score == bestScoreForRow[rIdx] {
                    bestCountForRow[rIdx, default: 0] += 1
                }
            }
        }

        candidatePairs.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.sIdx != rhs.sIdx { return lhs.sIdx < rhs.sIdx }
            return lhs.rIdx < rhs.rIdx
        }

        for pair in candidatePairs {
            guard !usedSessionIndices.contains(pair.sIdx),
                  !usedRowIndices.contains(pair.rIdx) else { continue }
            guard bestScoreForSession[pair.sIdx] == pair.score,
                  bestCountForSession[pair.sIdx] == 1,
                  bestScoreForRow[pair.rIdx] == pair.score,
                  bestCountForRow[pair.rIdx] == 1 else {
                continue
            }
            usedSessionIndices.insert(pair.sIdx)
            usedRowIndices.insert(pair.rIdx)
            matched.append(MatchedRowOverlay(
                session: active[pair.sIdx],
                rowCGFrame: rows[pair.rIdx].cgFrame,
                titleCGFrame: rows[pair.rIdx].titleFrame
            ))
        }

        let unmatched = active.enumerated().compactMap { idx, session in
            usedSessionIndices.contains(idx) ? nil : session
        }
        matched.sort { lhs, rhs in
            if lhs.session.displayPhase.sortPriority != rhs.session.displayPhase.sortPriority {
                return lhs.session.displayPhase.sortPriority < rhs.session.displayPhase.sortPriority
            }
            if lhs.rowCGFrame.origin.y != rhs.rowCGFrame.origin.y {
                return lhs.rowCGFrame.origin.y < rhs.rowCGFrame.origin.y
            }
            return lhs.session.conversationId < rhs.session.conversationId
        }
        return (matched, unmatched)
    }

    /// Builds a reduced MonitorSummary containing only sessions not matched onto visible sidebar rows.
    /// Optionally appends CLI sessions when user enabled `showCliInHUD`.
    public static func fallbackSummary(
        from original: MonitorSummary,
        unmatched: [ResolvedSession],
        includeCLI: Bool = false
    ) -> MonitorSummary {
        var waiting = unmatched.filter { $0.displayPhase == .waiting }
        var running = unmatched.filter { $0.displayPhase == .running || $0.displayPhase == .background }
        if includeCLI {
            waiting.append(contentsOf: original.cliSessions.filter { $0.displayPhase == .waiting })
            running.append(contentsOf: original.cliSessions.filter { $0.displayPhase == .running || $0.displayPhase == .background })
        }
        return MonitorSummary(
            generatedAt: original.generatedAt,
            waitingSessions: waiting,
            runningSessions: running,
            recentCompletedSessions: original.recentCompletedSessions,
            cliSessions: original.cliSessions,
            globalWaitingKeys: original.globalWaitingKeys
        )
    }
}

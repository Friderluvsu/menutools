import SwiftUI

struct AntigravitySessionsCard: View {
    @ObservedObject var manager: AntigravitySessionsManager
    @EnvironmentObject private var listState: SessionListState
    var stackRevealed: Bool? = nil
    var stackIndexBase: Int = 0

    private enum Item: Identifiable {
        /// `finish`: the chat is still open and its last turn finished unchecked.
        case live(AntigravitySession, finish: AntigravityFinish?)
        case ended(AntigravityEndedSession)

        var id: String {
            switch self {
            case .live(let session, _): "live:\(session.id)"
            case .ended(let item): "ended:\(item.id)"
            }
        }

        var project: String {
            switch self {
            case .live(let session, _): session.project
            case .ended(let item): item.project
            }
        }

        var tone: SessionStatusTone {
            switch self {
            case .live(let session, let finish): .antigravity(session, done: finish != nil)
            case .ended(let item): item.seen ? .idle : .ended
            }
        }

        /// When an unchecked finish happened, for newest-first order; nil for everything else.
        var finishedAt: Date? {
            switch self {
            case .live(_, let finish): finish?.finishedAt
            case .ended(let item): item.seen ? nil : item.endedAt
            }
        }
    }

    var body: some View {
        let tally = SessionStatusTally.antigravity(manager.sessions, ended: manager.ended, finished: manager.finished)
        MacToolsCard(padding: 7) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    SessionCardHeader(kind: .antigravity, tally: tally, listState: listState) {
                        manager.checkAll()
                    }
                    .sessionStackReveal(index: 0, revealed: stackRevealed, base: stackIndexBase)

                    if manager.sessions.isEmpty && manager.ended.isEmpty {
                        Text("No live sessions")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    } else {
                        SessionRowList(
                            kind: .antigravity, items: items, tally: tally, tone: \.tone, project: \.project
                        ) { item in
                            row(item, now: context.date)
                        }
                    }
                }
            }
        }
    }

    /// Ended rows newest first, then live conversations; unchecked finishes (ended or Done) newest
    /// first. The list then orders by state and keeps this order inside one.
    private var items: [Item] {
        let rows =
            manager.ended.sorted { $0.endedAt > $1.endedAt }.map(Item.ended)
            + manager.sessions.map { Item.live($0, finish: manager.finished[$0.id]) }
        return rows.enumerated()
            .sorted { lhs, rhs in
                let left = lhs.element.finishedAt ?? .distantPast
                let right = rhs.element.finishedAt ?? .distantPast
                return left == right ? lhs.offset < rhs.offset : left > right
            }
            .map(\.element)
    }

    @ViewBuilder
    private func row(_ item: Item, now: Date) -> some View {
        switch item {
        case .ended(let ended):
            AgentEndedRow(
                expansionID: "agy-ended:\(ended.id)",
                name: ended.name,
                project: ended.project,
                details: SessionDetailFields.antigravityEnded(ended),
                unchecked: !ended.seen,
                when: endedAgo(ended.endedAt, now: now)
            ) {
                manager.revealEnded(ended)
            } onCheck: {
                manager.check(ended.id)
            } onDismiss: {
                manager.dismiss(ended.id)
            }
        case .live(let session, let finish):
            AgentLiveRow(
                expansionID: "agy:\(session.id)",
                name: session.name,
                statusTitle: session.statusTitle,
                needsInput: session.needsInput,
                isRunning: session.status == "running",
                project: session.project,
                uptime: session.uptime(now: now),
                details: SessionDetailFields.antigravity(session),
                tooltip: session.tooltip,
                done: finish.map { endedAgo($0.finishedAt, now: now) },
                onCheck: { manager.check(session.id) }
            ) {
                manager.reveal(session)
            }
        }
    }
}

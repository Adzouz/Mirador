import Foundation

/// Moves the Linear ticket of a task to Done once its PR merges (opt-in: `AppSettings.closeLinearOnMerge`).
/// Strapi PRs carry no Linear key (the repo is public), so Linear's own merge automation never links them.
public enum LinearClose {
    /// Merged PRs older than this are left alone, so a ticket that keeps waiting is not queried forever.
    static let window: TimeInterval = 14 * 86400

    public struct Candidate: Equatable, Sendable {
        public var taskID: UUID
        public var key: String
        public var prNumber: Int
    }

    struct Nodes<T: Decodable & Sendable>: Decodable, Sendable { var nodes: [T] }
    struct URLNode: Decodable, Sendable { var url: String }

    public struct Ticket: Decodable, Sendable {
        public struct State: Decodable, Sendable {
            var id: String?
            var name: String
            var type: String
            var position: Double?
        }
        struct Team: Decodable, Sendable { var states: Nodes<State> }

        var id: String
        var identifier: String
        var state: State
        var attachments: Nodes<URLNode>
        var team: Team
    }

    public enum Decision: Equatable, Sendable {
        case alreadyClosed(String)
        /// Other PRs attached to the ticket are still open.
        case wait(for: [Int])
        case noDoneState
        case move(stateID: String, stateName: String)
    }

    public enum Outcome: Equatable, Sendable {
        case moved(String)
        case alreadyClosed(String)
        case failed(String)
    }

    /// My merged tasks with a ticket, merged since the setting was turned on and not handled yet.
    public static func candidates(in data: StoreData, now: Date = .now) -> [Candidate] {
        guard data.settings.closeLinearOnMerge, let since = data.settings.closeLinearOnMergeSince else { return [] }
        let from = max(since, now.addingTimeInterval(-window))
        return data.tasks.compactMap { t in
            guard t.status == .merged, t.isMine(me: data.githubLogin),
                  let key = t.linearKey, let pr = t.prNumber, t.linearClosedForPR != pr,
                  let mergedAt = t.history.last(where: { $0.status == .merged })?.at, mergedAt >= from
            else { return nil }
            return Candidate(taskID: t.id, key: key, prNumber: pr)
        }
    }

    /// Done is the team's first completed status. A PR Mirador does not know as merged or closed keeps it waiting.
    public static func decide(_ ticket: Ticket, pr: Int, tasks: [TrackedTask]) -> Decision {
        if ["completed", "canceled", "duplicate"].contains(ticket.state.type) { return .alreadyClosed(ticket.state.name) }
        let others = Set(ticket.attachments.nodes.compactMap { LinkParser.parse($0.url)?.prNumber }).subtracting([pr])
        let open = others.filter { n in !tasks.contains { $0.prNumber == n && $0.status.isFinished } }
        if !open.isEmpty { return .wait(for: open.sorted()) }
        let done = ticket.team.states.nodes
            .filter { $0.type == "completed" && $0.id != nil }
            .min { ($0.position ?? 0) < ($1.position ?? 0) }
        guard let done, let id = done.id else { return .noDoneState }
        return .move(stateID: id, stateName: done.name)
    }

    /// Marks the ticket handled for this PR, so it is not tried again, and notes what happened on the task.
    public static func record(_ c: Candidate, _ outcome: Outcome, in data: inout StoreData, at date: Date = .now) {
        guard let i = data.tasks.firstIndex(where: { $0.id == c.taskID }) else { return }
        data.tasks[i].linearClosedForPR = c.prNumber
        switch outcome {
        case .moved(let state):
            data.tasks[i].linearState = state
            data.tasks[i].addNote("Moved \(c.key) to \(state) in Linear: #\(c.prNumber) merged.", at: date)
        case .failed(let reason):
            data.tasks[i].addNote("Could not move \(c.key) to Done in Linear: \(reason)", at: date)
        case .alreadyClosed(let state):
            data.tasks[i].linearState = state
        }
    }

    /// A line for the notification, or nil when there is nothing to tell.
    public static func message(_ c: Candidate, _ outcome: Outcome) -> String? {
        switch outcome {
        case .moved(let state): "\(c.key) moved to \(state) · #\(c.prNumber) merged"
        case .failed(let reason): "Could not move \(c.key) to Done · \(reason)"
        case .alreadyClosed: nil
        }
    }

    /// Network pass: one query per candidate, one update per ticket to move. Returns the lines to notify.
    /// A temporary error leaves the candidate for the next sync; any other error is recorded and not retried.
    public static func run(store: Store, apiKey: String) -> [String] {
        var lines: [String] = []
        for c in candidates(in: store.load()) {
            let outcome: Outcome
            do {
                let ticket = try LinearAPI.ticketToClose(c.key, apiKey: apiKey)
                switch decide(ticket, pr: c.prNumber, tasks: store.load().tasks) {
                case .wait:
                    continue
                case .alreadyClosed(let state):
                    outcome = .alreadyClosed(state)
                case .noDoneState:
                    outcome = .failed("its team has no completed status.")
                case .move(let stateID, let stateName):
                    try LinearAPI.move(ticket.id, to: stateID, apiKey: apiKey)
                    outcome = .moved(stateName)
                }
            } catch where isTemporary(error) {
                continue
            } catch LinearAPI.LinearError.unauthorized {
                outcome = .failed("Linear refused it. The API key may be read-only.")
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            store.update { record(c, outcome, in: &$0) }
            if let line = message(c, outcome) { lines.append(line) }
        }
        return lines
    }

    /// Network errors, HTTP 429 / 5xx and Linear's rate limit pass; the 14-day window stops the retries.
    static func isTemporary(_ error: Error) -> Bool {
        if error is URLError { return true }
        guard case LinearAPI.LinearError.http(let message) = error else { return false }
        let lower = message.lowercased()
        if lower.contains("rate limit") || lower.contains("ratelimit") { return true }
        guard lower.hasPrefix("http "), let code = Int(lower.dropFirst(5)) else { return false }
        return code == 429 || code >= 500
    }
}

extension LinearAPI {
    public static func ticketToClose(_ identifier: String, apiKey: String) throws -> LinearClose.Ticket {
        struct Body: Decodable { var issue: LinearClose.Ticket }
        let query = """
        query($id: String!) {
          issue(id: $id) {
            id identifier
            state { name type }
            attachments { nodes { url } }
            team { states { nodes { id name type position } } }
          }
        }
        """
        return try request(query, variables: ["id": identifier], key: apiKey, as: Body.self).issue
    }

    public static func move(_ issueID: String, to stateID: String, apiKey: String) throws {
        struct Body: Decodable {
            struct Result: Decodable { var success: Bool }
            var issueUpdate: Result
        }
        let mutation = "mutation($id: String!, $state: String!) { issueUpdate(id: $id, input: { stateId: $state }) { success } }"
        let body = try request(mutation, variables: ["id": issueID, "state": stateID], key: apiKey, as: Body.self)
        guard body.issueUpdate.success else { throw LinearError.http("the update was refused.") }
    }
}

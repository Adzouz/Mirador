import Foundation

/// Moves a checkout to the latest commits of what it follows: its upstream (like `git pull --ff-only`), else its PR
/// (`refs/pull/<n>/head`, for detached `gh pr checkout`s), else the same branch name on the strapi/strapi remote.
/// Beyond a fast-forward, it follows a branch rewritten on the remote (force-push, commits dropped or reworded) only
/// when every commit of the checkout was on that remote at some point and none of the dropped ones are the user's.
/// Dropping anything else is for the user to confirm.
public enum BranchUpdate {
    /// Where the latest commits come from.
    public struct Source: Equatable, Sendable {
        /// A remote name, a URL, or "." for a local branch.
        public var remote: String
        /// `refs/heads/…` or `refs/pull/<n>/head`.
        public var ref: String
        /// The remote-tracking copy of `ref`, when there is one: its reflog holds the versions fetched so far.
        public var trackingRef: String?
        /// "origin/fix/thing", "#123", "owner:branch".
        public var label: String
    }

    public struct Divergence: Equatable, Sendable {
        public var source: Source
        /// Commits in the checkout that the new version does not have.
        public var commits: Int
        /// How many of them the user wrote or committed (`user.email`, or their GitHub noreply address); nil when
        /// neither is known.
        public var mine: Int?
        /// The checkout's commit and the fetched one these counts were made from: a confirmation covers only them.
        public var head: String
        public var latest: String
    }

    public enum Outcome: Equatable, Sendable {
        case upToDate(Source)
        case updated(from: String, to: String, Source)
        /// Following the new version would drop commits that may be local work.
        case diverged(Divergence)
        case failed(String)
    }

    /// How long a fetch may take: a stalled network must not leave the checkout "updating" forever.
    static let fetchTimeout: TimeInterval = 180
    /// Where the fetched version goes: `refs/worktree/` is per checkout, unlike `FETCH_HEAD`, which any other fetch in
    /// the checkout (the user's, another update) overwrites.
    static let fetchedRef = "refs/worktree/mirador/update"

    /// `replacing`, a divergence the user confirmed, follows the new version over the commits it counted, and only while
    /// both the checkout and the fetched version are still the ones it was made from (otherwise it is evaluated again).
    /// `login`: the user's GitHub login, whose noreply address marks commits made on GitHub as theirs.
    /// Uncommitted changes are always kept: git refuses to move rather than overwrite them, and nothing that drops commits
    /// runs while changes are staged (`reset --keep` resets the index).
    public static func run(at path: String, prNumber: Int? = nil, replacing: Divergence? = nil, login: String? = nil) -> Outcome {
        if let operation = operationInProgress(at: path) {
            return .failed("A \(operation) is in progress in this checkout. Finish or abort it, then update again.")
        }
        guard let source = source(at: path, prNumber: prNumber) else {
            return .failed("Nothing to update from: no remote branch or PR for this checkout.")
        }
        guard let head = commit("HEAD", in: path) else { return .failed("Could not read the current commit.") }
        let fetch = Shell.git(["fetch", "--quiet", "--no-write-fetch-head", source.remote, "+\(source.ref):\(fetchedRef)"],
                              in: path, timeout: fetchTimeout)
        defer { Shell.git(["update-ref", "-d", fetchedRef], in: path) }
        guard fetch.status == 0 else { return .failed(fetchError(fetch, source: source)) }
        guard let latest = commit(fetchedRef, in: path) else { return .failed("Could not read the fetched commit.") }

        if latest == head { return .upToDate(source) }
        let range = "\(latest)..\(head)"
        let staged = Outcome.failed("Commit or unstage your staged changes, then update again.")
        let diverged = { () -> Outcome in
            if hasStagedChanges(in: path) { return staged }
            return .diverged(Divergence(source: source, commits: count(range, in: path), mine: mine(range, in: path, login: login),
                                        head: head, latest: latest))
        }
        // The last commit of HEAD that was on the remote branch, per its reflog (`git pull --rebase`'s fork point).
        let lastOnRemote = source.trackingRef.flatMap { output(["merge-base", "--fork-point", $0, head], in: path) }
        let move: [String]
        if isAncestor(head, of: latest, in: path) {
            move = ["merge", "--ff-only", "--quiet", latest]
        } else if let replacing, replacing.head == head, replacing.latest == latest {
            move = ["reset", "--keep", latest]
        } else if lastOnRemote == head {
            // Every commit here was on the remote, which rewrote or dropped some. A pushed commit of the user's is in
            // that reflog too: never drop it unasked (nor anything when the user is unknown).
            guard mine(range, in: path, login: login) == 0 else { return diverged() }
            move = ["reset", "--keep", latest]
        } else if isAncestor(latest, of: head, in: path), let lastOnRemote, isAncestor(lastOnRemote, of: latest, in: path) {
            // Only commits that were never pushed: nothing to pull. Without a remote-tracking ref (a detached PR or a
            // fork checkout) nothing tells them from commits the author dropped, so the user is asked.
            return .upToDate(source)
        } else {
            return diverged()
        }
        // The checks above hold for the HEAD read before the fetch; a commit made meanwhile was never looked at.
        guard commit("HEAD", in: path) == head else {
            return .failed("The checkout changed during the update. Update again.")
        }
        if move.first == "reset", hasStagedChanges(in: path) { return staged }
        let moved = Shell.git(move, in: path)
        return moved.status == 0 ? .updated(from: head, to: latest, source) : .failed(moveError(moved.stderr))
    }

    /// A rebase, merge, cherry-pick, revert or bisect stopped in the checkout: git moves HEAD under them without a word.
    static func operationInProgress(at path: String) -> String? {
        let markers = [("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"),
                       ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")]
        let r = Shell.git(["rev-parse"] + markers.flatMap { ["--git-path", $0.0] }, in: path)
        guard r.status == 0 else { return nil }
        for (marker, gitPath) in zip(markers, r.stdout.split(separator: "\n").map(String.init)) {
            let full = (gitPath as NSString).isAbsolutePath ? gitPath : (path as NSString).appendingPathComponent(gitPath)
            if FileManager.default.fileExists(atPath: full) { return marker.1 }
        }
        return nil
    }

    // MARK: Source

    static func source(at path: String, prNumber: Int?) -> Source? {
        let branch = output(["symbolic-ref", "--quiet", "--short", "HEAD"], in: path)
        if let branch,
           let remote = output(["config", "--get", "branch.\(branch).remote"], in: path),
           let merge = output(["config", "--get", "branch.\(branch).merge"], in: path) {
            let tracking = remote == "." ? nil
                : output(["rev-parse", "--symbolic-full-name", "\(branch)@{upstream}"], in: path).flatMap { $0.hasPrefix("refs/remotes/") ? $0 : nil }
            return Source(remote: remote, ref: merge, trackingRef: tracking, label: label(remote: remote, ref: merge, tracking: tracking))
        }
        let remote = remote(for: GitHubSync.repo, in: Shell.git(["remote", "-v"], in: path).stdout) ?? "origin"
        if branch == nil, let prNumber {
            return Source(remote: remote, ref: "refs/pull/\(prNumber)/head", trackingRef: nil, label: "#\(prNumber)")
        }
        if let branch {
            return Source(remote: remote, ref: "refs/heads/\(branch)", trackingRef: "refs/remotes/\(remote)/\(branch)",
                          label: "\(remote)/\(branch)")
        }
        return nil
    }

    static func label(remote: String, ref: String, tracking: String?) -> String {
        if let tracking { return String(tracking.dropFirst("refs/remotes/".count)) }
        if let number = pullNumber(in: ref) { return "#\(number)" }
        let branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        if remote == "." { return branch }
        if let owner = githubOwner(of: remote) { return "\(owner):\(branch)" }
        return "\(remote)/\(branch)"
    }

    /// `refs/pull/123/head` → 123
    static func pullNumber(in ref: String) -> Int? {
        let parts = ref.split(separator: "/")
        guard parts.count == 4, parts[0] == "refs", parts[1] == "pull", parts[3] == "head" else { return nil }
        return Int(parts[2])
    }

    /// `git@github.com:owner/repo.git`, `https://github.com/owner/repo` → owner
    static func githubOwner(of url: String) -> String? {
        guard let range = url.range(of: #"github\.com[:/][^/]+/"#, options: .regularExpression) else { return nil }
        let owner = url[range].dropFirst("github.com/".count).dropLast()
        return owner.isEmpty ? nil : String(owner)
    }

    /// The remote pointing at `owner/repo` on GitHub, from `git remote -v`.
    static func remote(for repo: String, in remotes: String) -> String? {
        for line in remotes.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard fields.count >= 2 else { continue }
            var url = fields[1].lowercased()
            if url.hasSuffix("/") { url.removeLast() }
            if url.hasSuffix(".git") { url.removeLast(4) }
            if url.hasSuffix("github.com/\(repo)") || url.hasSuffix("github.com:\(repo)") { return String(fields[0]) }
        }
        return nil
    }

    // MARK: History

    static func commit(_ rev: String, in path: String) -> String? {
        output(["rev-parse", "--verify", "--quiet", "\(rev)^{commit}"], in: path)
    }

    static func isAncestor(_ a: String, of b: String, in path: String) -> Bool {
        Shell.git(["merge-base", "--is-ancestor", a, b], in: path).status == 0
    }

    static func count(_ range: String, in path: String) -> Int {
        output(["rev-list", "--count", range], in: path).flatMap { Int($0) } ?? 0
    }

    /// Commits the user wrote or committed: a suggestion applied on GitHub is committed by GitHub, a rebased commit by
    /// whoever rebased it. The user is `user.email`, or their GitHub noreply address (commits made on github.com).
    static func mine(_ range: String, in path: String, login: String?) -> Int? {
        let email = output(["config", "--get", "user.email"], in: path)?.lowercased()
        let login = login?.lowercased()
        guard email != nil || login != nil else { return nil }
        return Shell.git(["log", "--format=%ae %ce", range], in: path).stdout
            .split(separator: "\n").filter { line in
                line.lowercased().split(separator: " ").contains { isUser(String($0), email: email, login: login) }
            }.count
    }

    /// `login@users.noreply.github.com`, or `<id>+login@users.noreply.github.com` for accounts made since 2017.
    static func isUser(_ address: String, email: String?, login: String?) -> Bool {
        if address == email { return true }
        guard let login else { return false }
        let noreply = "\(login)@users.noreply.github.com"
        return address == noreply || address.hasSuffix("+" + noreply)
    }

    /// A staged version `reset --keep` would lose.
    static func hasStagedChanges(in path: String) -> Bool {
        Shell.git(["diff", "--cached", "--quiet"], in: path).status == 1
    }

    static func output(_ args: [String], in path: String) -> String? {
        let r = Shell.git(args, in: path)
        let text = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && !text.isEmpty ? text : nil
    }

    // MARK: Errors

    static func fetchError(_ fetch: Shell.Result, source: Source) -> String {
        if fetch.timedOut { return "Could not fetch \(source.label): no answer from the remote. Check your connection, then update again." }
        if fetch.stderr.contains("couldn't find remote ref") { return "\(source.label) is not on the remote." }
        return "Could not fetch \(source.label): \(firstLine(of: fetch.stderr))"
    }

    /// Git refusing to overwrite local changes, in plain words.
    static func moveError(_ stderr: String) -> String {
        guard stderr.contains("would be overwritten") || stderr.contains("not uptodate") else { return firstLine(of: stderr) }
        var files = stderr.split(separator: "\n").filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }
        if files.isEmpty, let entry = stderr.range(of: #"Entry '[^']+'"#, options: .regularExpression) {
            files = [String(stderr[entry].dropFirst("Entry '".count).dropLast())]
        }
        let list = files.prefix(3).joined(separator: ", ") + (files.count > 3 ? "…" : "")
        return (files.isEmpty ? "Local changes" : "Local changes to \(list)")
            + " would be overwritten. Commit, stash or move them, then update again."
    }

    static func firstLine(of stderr: String) -> String {
        let line = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "unknown error"
        for prefix in ["fatal: ", "error: "] where line.hasPrefix(prefix) { return String(line.dropFirst(prefix.count)) }
        return line
    }
}

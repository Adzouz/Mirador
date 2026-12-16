import AppKit
import Foundation
import Observation
import MiradorCore
import UserNotifications

@MainActor
@Observable
final class AppModel {
    let store = Store()

    var tasks: [TrackedTask] = []
    var worktrees: [Worktree] = []
    var running: [RunningEnvironment] = []
    var runningStates: [String: EnvironmentState] = [:]
    var lastSync: Date?
    var syncing = false
    var busyEnvironment: String?
    var errorMessage: String?
    var pings: [Ping] = []
    var me: String?

    enum Connection: Equatable {
        case checking, connected, failed(String)
    }
    var githubConnection: Connection = .checking
    var linearConnection: Connection = .checking
    var linearUser: String?
    var settings = AppSettings()
    var linearAuthFailed = false

    /// Linear needs attention: no key yet, or the saved one stopped working.
    var linearNeedsKey: Bool { linearKeyLoaded && (!hasLinearKey || linearAuthFailed) }

    func saveSettings(_ new: AppSettings) {
        store.update { $0.settings = new }
        reload()
        refreshWorktrees()
        sync()
    }

    private var storeModified: Date?
    private var timers: [Timer] = []

    init() {
        requestNotificationPermission()
        reload()
        refreshWorktrees()
        timers.append(.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfChanged() }
        })
        timers.append(.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollEnvironment() }
        })
        timers.append(.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        })
        pollEnvironment()
        sync()
        loadLinearKey()
    }

    // MARK: Store

    func reload() {
        let data = store.load()
        tasks = data.tasks
        running = data.runningEnvironments
        lastSync = data.lastGitHubSync
        pings = data.pings
        me = data.githubLogin
        settings = data.settings
        linearAuthFailed = data.linearAuthFailed == true
        storeModified = modificationDate()
        if focusMode { updateFocus() }
    }

    // MARK: Focus mode

    /// One task at a time: no counts, no pings, no notifications.
    var focusMode: Bool = UserDefaults.standard.bool(forKey: "focusMode") {
        didSet {
            UserDefaults.standard.set(focusMode, forKey: "focusMode")
            if focusMode { focusTransition = nil; updateFocus() }
        }
    }
    private(set) var focusTaskID: TrackedTask.ID? = UserDefaults.standard.string(forKey: "focusTask").flatMap(UUID.init) {
        didSet { UserDefaults.standard.set(focusTaskID?.uuidString, forKey: "focusTask") }
    }
    /// Skipped tasks, most recent last. Out of the way, not snoozed: they come back when nothing else is left.
    private(set) var focusSkipped: [TrackedTask.ID] = (UserDefaults.standard.stringArray(forKey: "focusSkipped") ?? []).compactMap(UUID.init) {
        didSet { UserDefaults.standard.set(focusSkipped.map(\.uuidString), forKey: "focusSkipped") }
    }
    /// What happened to the task that was just in focus ("… is now Waiting for review"), shown once on the next one.
    var focusTransition: String?

    var focusItem: Focus.Item? { focusTaskID.flatMap { id in focusQueue.first { $0.id == id } } }
    var skippedTasks: [TrackedTask] { focusSkipped.reversed().compactMap { id in tasks.first { $0.id == id } } }

    private func updateFocus() {
        let queue = focusQueue
        let pruned = Focus.pruneSkipped(focusSkipped, queue: queue)
        if pruned != focusSkipped { focusSkipped = pruned }
        let next = Focus.pick(queue, current: focusTaskID, skipped: focusSkipped)?.id
        guard next != focusTaskID else { return }
        // The task left the user's side on its own (sync, agent, a status set by hand): say where it went.
        if let old = focusTaskID, !focusSkipped.contains(old), let task = tasks.first(where: { $0.id == old }) {
            focusTransition = "“\(task.title)” is now \(task.status.label.lowercased())."
        }
        focusTaskID = next
    }

    func skipFocus() {
        guard let id = focusTaskID else { return }
        focusSkipped.removeAll { $0 == id }
        focusSkipped.append(id)
        focusTransition = nil
        updateFocus()
    }

    /// Brings a skipped task back as the one in focus; the current one goes on the stack.
    func resumeSkipped(_ id: TrackedTask.ID) {
        if let current = focusTaskID, current != id { focusSkipped.append(current) }
        focusSkipped.removeAll { $0 == id }
        focusTaskID = id
        focusTransition = nil
    }

    /// Takes a task off the stack without focusing it: it is picked again in its normal turn.
    func unskip(_ id: TrackedTask.ID) {
        focusSkipped.removeAll { $0 == id }
        updateFocus()
    }

    private func reloadIfChanged() {
        if modificationDate() != storeModified { reload() }
    }

    private func modificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: store.fileURL.path))?[.modificationDate] as? Date
    }

    func mutate(_ id: TrackedTask.ID, _ body: @escaping (inout TrackedTask) -> Void) {
        store.update { data in
            guard let i = data.tasks.firstIndex(where: { $0.id == id }) else { return }
            body(&data.tasks[i])
            data.tasks[i].updatedAt = .now
        }
        reload()
    }

    /// Sets the QA mark and mirrors it as a `qa-done` / `qa-skipped` label on the PR.
    func setQA(_ task: TrackedTask, _ state: QAState) {
        mutate(task.id) {
            $0.qaState = state == .pending ? nil : state
            $0.qaChangedAt = .now
        }
        guard let pr = task.prNumber else { return }
        Task.detached {
            let error = GitHubSync.setQALabel(pr: pr, to: state)
            await MainActor.run {
                if let error { self.errorMessage = "QA label on #\(pr): \(error)" }
            }
        }
    }

    var focusQueue: [Focus.Item] { Focus.queue(tasks, me: me) }
    var waitingOnOthers: [TrackedTask] { Focus.waitingOnOthers(tasks, me: me) }
    var snoozedTasks: [TrackedTask] { tasks.filter { !$0.archived && !$0.status.isFinished && $0.isSnoozed() } }

    enum Snooze: CaseIterable {
        case tomorrow, nextWeek

        var label: String {
            switch self {
            case .tomorrow: "Until tomorrow"
            case .nextWeek: "Until next week"
            }
        }

        /// 9:00 tomorrow, or 9:00 next Monday.
        var date: Date {
            let cal = Calendar.current
            let start = cal.startOfDay(for: .now)
            let day: Date = switch self {
            case .tomorrow: cal.date(byAdding: .day, value: 1, to: start)!
            case .nextWeek: cal.nextDate(after: start, matching: DateComponents(weekday: 2), matchingPolicy: .nextTime)!
            }
            return cal.date(byAdding: .hour, value: 9, to: day)!
        }
    }

    /// Not through `mutate`: snoozing is not activity on the task and must not bump `updatedAt`.
    func snooze(_ id: TrackedTask.ID, until date: Date?) {
        store.update { data in
            guard let i = data.tasks.firstIndex(where: { $0.id == id }) else { return }
            data.tasks[i].snoozedUntil = date
        }
        reload()
    }

    func setStatus(_ id: TrackedTask.ID, _ status: TaskStatus) {
        mutate(id) { $0.setStatus(status, source: "manual") }
    }

    var addingTask = false
    /// Task the link sheet is open for.
    var linkingTask: TrackedTask.ID?
    var showingOnboarding = false

    func showAdd() {
        NSApp.activate(ignoringOtherApps: true)
        addingTask = true
    }

    @discardableResult
    func add(_ preview: LinkPreview) -> TrackedTask.ID {
        let worktrees = worktrees
        let id = store.update { data in
            data.tasks[preview.insert(into: &data, worktrees: worktrees)].id
        }
        reload()
        sync()
        return id
    }

    func showLink(_ id: TrackedTask.ID) {
        NSApp.activate(ignoringOtherApps: true)
        linkingTask = id
    }

    /// Links the PR / issue / ticket to the task, merging in the task that tracked it before, if any.
    func link(_ preview: LinkPreview, to id: TrackedTask.ID) {
        store.update { $0.link(preview.taskLink, to: id, details: preview) }
        reload()
        sync()
    }

    func unlink(_ link: TaskLink, from id: TrackedTask.ID) {
        store.update { $0.unlink(link, from: id) }
        reload()
    }

    func delete(_ id: TrackedTask.ID) {
        store.update { $0.tasks.removeAll { $0.id == id } }
        reload()
    }

    // MARK: Pings

    var unreadPings: [Ping] { pings.filter { !$0.read } }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func notify(_ new: [Ping]) {
        // Still recorded in Pings; just no banner while focusing.
        guard !focusMode else { return }
        for ping in new {
            let content = UNMutableNotificationContent()
            content.title = ping.headline
            content.body = ping.title
            content.sound = .default
            content.userInfo = ["url": ping.url, "id": ping.id]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: ping.id, content: content, trigger: nil))
        }
    }

    func openPing(_ ping: Ping) {
        open(URL(string: ping.url))
        markRead(ping.id)
    }

    func deletePing(_ id: String) {
        store.update { $0.pings.removeAll { $0.id == id } }
        reload()
    }

    func deletePings(_ ids: Set<String>) {
        store.update { $0.pings.removeAll { ids.contains($0.id) } }
        reload()
    }

    func markRead(_ ids: Set<String>) {
        store.update { data in
            for i in data.pings.indices where ids.contains(data.pings[i].id) { data.pings[i].read = true }
        }
        reload()
    }

    func markRead(_ id: String? = nil) {
        store.update { data in
            for i in data.pings.indices where id == nil || data.pings[i].id == id { data.pings[i].read = true }
        }
        reload()
    }

    // MARK: Linear

    /// Read off the main thread: after a rebuild macOS may ask for Keychain access, and that must not block launch.
    private(set) var linearKey: String?
    private(set) var linearKeyLoaded = false
    var hasLinearKey: Bool { linearKey != nil }
    private var syncAgain = false

    private func loadLinearKey() {
        Task.detached {
            let key = LinearAPI.apiKey
            await MainActor.run {
                self.linearKey = key
                self.linearKeyLoaded = true
                if key != nil { self.syncLinear() }
            }
        }
    }

    func setLinearKey(_ key: String?) {
        Keychain.write(LinearAPI.keyAccount, key)
        linearKey = key
        linearKeyLoaded = true
        linearConnection = .checking
        linearError = nil
        // With no key, syncLinear returns at once: clear the old Linear state here, not after a sync.
        if key == nil { linearUser = nil }
        updateErrorMessage()
        store.update { $0.linearAuthFailed = nil }
        reload()
        if key != nil { syncLinear() }
    }

    // MARK: Sync

    /// GitHub and local branches. Linear runs alongside on its own (`syncLinear`), so one failing or being slow
    /// does not hold the other back.
    func sync() {
        guard !syncing else { syncAgain = true; return }
        syncing = true
        syncLinear()
        let store = store
        let generation = worktreesGeneration
        Task.detached {
            // Removed while the app was closed: unlinked tasks get matched again below.
            EnvironmentRunner.forgetRemovedCheckouts(store: store)
            let worktrees = Worktrees.list(settings: store.load().settings)
            let activity = LocalWork.activity(in: worktrees)
            var pings: [Ping] = []
            var githubError: String?

            do {
                let open = store.load()
                let snap = try GitHubSync.fetch(tracking: open.openPRNumbers, issues: open.openIssueNumbers)
                let inputs = Pings.fetch(previous: store.load())
                pings += store.update { data in
                    GitHubSync.apply(snap, to: &data, worktrees: worktrees)
                    return Pings.apply(snapshot: snap, inputs: inputs, to: &data)
                }
            } catch {
                githubError = error.localizedDescription
            }

            store.update { data in
                LocalWork.apply(worktrees: worktrees, activity: activity, to: &data)
                for i in data.tasks.indices where data.tasks[i].worktreePath == nil {
                    data.tasks[i].worktreePath = Worktrees.match(data.tasks[i], in: worktrees)?.path
                }
                Archive.apply(to: &data)
            }

            SyncLog.write(githubError ?? "ok")
            let newPings = pings
            let ghError = githubError
            await MainActor.run {
                self.githubConnection = ghError.map { .failed($0) } ?? .connected
                self.githubError = ghError
                self.notify(newPings)
                self.applyWorktrees(worktrees, fetched: generation)
                self.syncing = false
                self.updateErrorMessage()
                if self.syncAgain {
                    self.syncAgain = false
                    self.sync()
                }
                self.reload()
            }
        }
    }

    private var syncingLinear = false
    private var syncLinearAgain = false
    private var githubError: String?
    private var linearError: String?

    private func updateErrorMessage() {
        let errors = [githubError, linearError].compactMap { $0 }
        errorMessage = errors.isEmpty ? nil : errors.joined(separator: " · ")
    }

    /// Assigned / started tickets, priorities and mentions. Its own step so the Linear status is known within
    /// seconds of launch instead of after the (slower) GitHub sync.
    func syncLinear() {
        guard let linearKey else { return }
        guard !syncingLinear else { syncLinearAgain = true; return }
        syncingLinear = true
        let store = store
        Task.detached {
            let worktrees = Worktrees.list(settings: store.load().settings)
            var pings: [Ping] = []
            var linearError: String?
            var linearUser: String?
            var moved: [String] = []
            do {
                let snap = try LinearAPI.fetch(key: linearKey)
                linearUser = snap.viewerName
                pings += store.update { data in
                    defer { data.lastLinearSync = .now }
                    return LinearAPI.apply(snap, to: &data, worktrees: worktrees)
                }
                let assigned = Set(snap.assigned.map(\.identifier))
                // Done tickets leave the assigned list: their tasks only learn it here.
                let others = store.load().openLinearKeys.filter { !assigned.contains($0) }
                let issues = try LinearAPI.issues(others, key: linearKey)
                store.update {
                    LinearAPI.refresh(issues, in: &$0)
                    Archive.apply(to: &$0)
                    $0.linearAuthFailed = false
                }
                moved = LinearClose.run(store: store, apiKey: linearKey)
            } catch LinearAPI.LinearError.unauthorized {
                linearError = LinearAPI.LinearError.unauthorized.localizedDescription
                pings += store.update { data -> [Ping] in
                    // One ping per breakage, not one per sync.
                    guard data.linearAuthFailed != true else { return [] }
                    data.linearAuthFailed = true
                    let ping = Ping(id: "linear-auth-\(Int(Date().timeIntervalSince1970))", reason: .linearAuth,
                                    title: "Open Mirador → Settings and paste a new Linear API key.",
                                    url: "https://linear.app/settings/account/security", prNumber: nil)
                    data.pings.insert(ping, at: 0)
                    return [ping]
                }
            } catch {
                linearError = error.localizedDescription
            }
            if let linearError { SyncLog.write(linearError) }
            for line in moved { SyncLog.write(line) }
            let newPings = pings
            let movedLines = moved
            let (lnError, lnUser) = (linearError, linearUser)
            await MainActor.run {
                self.syncingLinear = false
                if self.syncLinearAgain {
                    self.syncLinearAgain = false
                    self.syncLinear()
                }
                // The key was removed or replaced while this ran: its result is stale.
                guard self.linearKey == linearKey else { return }
                self.linearConnection = lnError.map { .failed($0) } ?? .connected
                if let lnUser { self.linearUser = lnUser }
                self.linearError = lnError
                self.updateErrorMessage()
                self.notify(newPings)
                if !self.focusMode { for line in movedLines { self.notifyNow(title: "Linear", body: line) } }
                self.reload()
            }
        }
    }

    /// Bumped whenever a worktree is created or removed, so a list fetched before that cannot overwrite a newer one.
    private var worktreesGeneration = 0

    private func applyWorktrees(_ list: [Worktree], fetched generation: Int) {
        if generation == worktreesGeneration { worktrees = list } else { refreshWorktrees() }
    }

    func refreshWorktrees() {
        let generation = worktreesGeneration
        Task.detached {
            let list = Worktrees.list(settings: self.store.load().settings)
            await MainActor.run { self.applyWorktrees(list, fetched: generation) }
        }
    }

    func worktree(for task: TrackedTask) -> Worktree? {
        Worktrees.resolve(task, in: worktrees)
    }

    /// The task a worktree is for, preferring active ones.
    func primaryTask(for worktree: Worktree) -> TrackedTask? {
        tasks(for: worktree).sorted { a, b in
            if a.status.isFinished != b.status.isFinished { return !a.status.isFinished }
            return a.updatedAt > b.updatedAt
        }.first
    }

    /// "#12345 · fix(upload): add rotate…" rather than a folder name.
    func environmentTitle(for path: String) -> String {
        guard let wt = worktrees.first(where: { $0.path == path }) else { return (path as NSString).lastPathComponent }
        if wt.path == (settings.repoPath as NSString).standardizingPath {
            return "Monorepo · \(wt.branch ?? "detached")"
        }
        if let task = primaryTask(for: wt) {
            return (task.prNumber.map { "#\(String($0)) · " } ?? task.linearKey.map { "\($0) · " } ?? "") + task.title
        }
        return wt.branch ?? wt.name
    }

    var creatingWorktree: Set<TrackedTask.ID> = []

    /// Unlinks worktrees Cleanup removed from their tasks, and stops what is left of their environments.
    func forgetWorktrees(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        let removed = Set(paths)
        if removed.contains(lastWorktreePath) { lastWorktreePath = "" }
        worktrees.removeAll { removed.contains($0.path) }
        worktreesGeneration += 1
        let store = store
        Task.detached {
            EnvironmentRunner.forget(checkouts: removed, store: store)
            await MainActor.run {
                self.reload()
                self.refreshWorktrees()
            }
        }
    }

    private var followingCheckouts = false
    /// Modification dates of the worktrees folder and of git's list of worktrees: a change means a worktree was added or
    /// removed outside Mirador.
    private var worktreeFolderDates: [Date?]?

    /// Runs with the environment poll, so a worktree added or removed from a terminal or another tool shows within
    /// seconds instead of at the next sync. Off the main actor: a checkout on a stalled network share blocks its check.
    /// Archived tasks are left to the sync.
    private func followCheckouts() {
        guard !followingCheckouts else { return }
        followingCheckouts = true
        let folders = [settings.worktreesPath, (settings.repoPath as NSString).appendingPathComponent(".git/worktrees")]
        let known = Set(worktrees.map(\.path) + running.map(\.worktreePath) + tasks.filter { !$0.archived }.compactMap(\.worktreePath))
        let store = store
        Task.detached {
            let dates = folders.map { (try? FileManager.default.attributesOfItem(atPath: ($0 as NSString).standardizingPath))?[.modificationDate] as? Date }
            let gone = known.filter(Worktrees.isGone)
            if !gone.isEmpty { EnvironmentRunner.forgetRemovedCheckouts(store: store) }
            await MainActor.run {
                self.followingCheckouts = false
                let added = dates != self.worktreeFolderDates && self.worktreeFolderDates != nil
                self.worktreeFolderDates = dates
                if !gone.isEmpty {
                    self.worktrees.removeAll { gone.contains($0.path) }
                    if gone.contains(self.lastWorktreePath) { self.lastWorktreePath = "" }
                    self.worktreesGeneration += 1
                    self.reload()
                }
                if added || !gone.isEmpty { self.refreshWorktrees() }
            }
        }
    }

    func createWorktree(for task: TrackedTask) {
        creatingWorktree.insert(task.id)
        errorMessage = nil
        let settings = settings
        let store = store
        Task.detached {
            let result = Result { try WorktreeCreator.create(for: task, settings: settings) }
            if case .success(let created) = result {
                store.update { data in
                    guard let i = data.tasks.firstIndex(where: { $0.id == task.id }) else { return }
                    data.tasks[i].worktreePath = created.path
                    data.tasks[i].branch = data.tasks[i].branch ?? created.branch
                    // Already tracked, so the new branch must not spawn a second "local work" task.
                    if let branch = created.branch { data.seenBranches = (data.seenBranches ?? []) + [branch] }
                }
            }
            let list = Worktrees.list(settings: settings)
            await MainActor.run {
                self.creatingWorktree.remove(task.id)
                if case .failure(let error) = result { self.errorMessage = "Worktree: \(error.localizedDescription)" }
                self.worktreesGeneration += 1
                self.worktrees = list
                self.reload()
            }
        }
    }

    /// Worktrees that can be started (the first start installs dependencies), the ones with active tasks first.
    var startableWorktrees: [Worktree] {
        let repo = (settings.repoPath as NSString).standardizingPath
        return worktrees.sorted { a, b in
            if (a.path == repo) != (b.path == repo) { return a.path == repo }
            let ta = primaryTask(for: a), tb = primaryTask(for: b)
            let aa = ta.map { !$0.status.isFinished } ?? false, ab = tb.map { !$0.status.isFinished } ?? false
            if aa != ab { return aa }
            return (ta?.updatedAt ?? .distantPast) > (tb?.updatedAt ?? .distantPast)
        }
    }

    func tasks(for worktree: Worktree) -> [TrackedTask] {
        tasks.filter { self.worktree(for: $0)?.path == worktree.path && !$0.archived }
    }

    // MARK: Environments

    func state(of path: String) -> EnvironmentState {
        if busyEnvironment == path || fixing.contains(path) { return .starting }
        return runningStates[path] ?? .stopped
    }

    func port(for path: String) -> Int { settings.port(for: path) }

    /// "Installing dependencies… · 2m 10s" while an environment is starting.
    var startDetails: [String: String] = [:]

    private func updateStartDetails() {
        var details: [String: String] = [:]
        for env in running where runningStates[env.worktreePath] == .starting {
            let elapsed = Int(Date().timeIntervalSince(env.startedAt))
            let time = elapsed >= 60 ? "\(elapsed / 60)m \(elapsed % 60)s" : "\(elapsed)s"
            details[env.worktreePath] = "\(EnvironmentRunner.startupPhase(of: env.worktreePath, store: store).label) · \(time)"
        }
        for path in fixing { details[path] = "Pulling the latest changes…" }
        if details != startDetails { startDetails = details }
    }
    func isMonorepo(_ path: String) -> Bool { settings.isMonorepo(path) }
    var runningPaths: [String] { running.map(\.worktreePath) }
    /// Last Cleanup scan, shown at once when the tab is opened again.
    var cleanupReport: Cleanup.Report?
    /// Kept here, not in the view, so a scan started before the tab was left is still the one that counts.
    var cleanupGeneration = 0
    /// Fetch + GitHub pass in flight.
    var cleanupSyncingRemote = false

    /// The environment running in the same slot (monorepo / worktree) as `path`, if it is a different one.
    func slotConflict(for path: String) -> RunningEnvironment? {
        running.first { $0.worktreePath != path && isMonorepo($0.worktreePath) == isMonorepo(path) }
    }

    private func pollEnvironment() {
        followCheckouts()
        guard busyEnvironment == nil else { return }
        var states: [String: EnvironmentState] = [:]
        for env in running { states[env.worktreePath] = EnvironmentRunner.state(of: env.worktreePath, store: store) }
        if states != runningStates { runningStates = states }
        updateStartDetails()
        for (path, state) in states where state == .running { ensureAdmin(on: path) }
        adminChecked = adminChecked.filter { states[$0] == .running }
    }

    /// Checkouts already checked for a super admin during their current run.
    private var adminChecked: Set<String> = []

    /// On a fresh app (no admin yet), creates the configured super admin, like filling the welcome form.
    private func ensureAdmin(on path: String) {
        guard settings.autoCreateAdmin, !settings.adminEmail.isEmpty, !adminChecked.contains(path) else { return }
        adminChecked.insert(path)
        let port = port(for: path)
        let settings = settings
        let name = (path as NSString).lastPathComponent
        Task.detached {
            guard let password = Keychain.read(AdminBootstrap.passwordAccount) else { return }
            let credentials = AdminBootstrap.Credentials(
                email: settings.adminEmail, password: password,
                firstname: settings.adminFirstname.isEmpty ? "Admin" : settings.adminFirstname,
                lastname: settings.adminLastname
            )
            let outcome = AdminBootstrap.ensureAdmin(port: port, credentials: credentials)
            await MainActor.run {
                switch outcome {
                case .created:
                    self.notifyNow(title: "Super admin ready on \(name)", body: "Log in at :\(port) with \(settings.adminEmail)")
                case .alreadyHasAdmin:
                    break
                case .failed(let message):
                    self.errorMessage = "Admin on \(name): \(message)"
                    self.notifyNow(title: "Could not create the admin on \(name)", body: message)
                }
            }
        }
    }

    private func notifyNow(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func saveAdminPassword(_ password: String) {
        Task.detached { Keychain.write(AdminBootstrap.passwordAccount, password) }
    }

    /// Worktree last started (or picked) for Quickstart; the monorepo has its own slot.
    var lastWorktreePath: String = UserDefaults.standard.string(forKey: "quickstartPath") ?? "" {
        didSet { UserDefaults.standard.set(lastWorktreePath, forKey: "quickstartPath") }
    }

    var monorepo: Worktree? { worktrees.first { isMonorepo($0.path) } }

    /// Worktrees offered in the worktree slot (the monorepo excluded).
    var worktreeChoices: [Worktree] { startableWorktrees.filter { !isMonorepo($0.path) } }

    /// The worktree for the sidebar / menu bar shortcut: the running one, else the last launched, else the first.
    var quickWorktree: Worktree? {
        let choices = worktreeChoices
        if let running = running.first(where: { !isMonorepo($0.worktreePath) }),
           let wt = choices.first(where: { $0.path == running.worktreePath }) { return wt }
        return choices.first { $0.path == lastWorktreePath } ?? choices.first
    }

    /// One start or stop at a time, and no start while the checkout's branch is updating (it restarts after).
    func canStart(_ path: String) -> Bool { busyEnvironment == nil && !updatingBranch.contains(path) }

    /// Updated or fixed checkouts waiting for another start or stop to finish before they restart.
    private var pendingRestarts: [(path: String, setup: Bool)] = []

    private func startPendingRestart() {
        guard busyEnvironment == nil else { return }
        while !pendingRestarts.isEmpty {
            let next = pendingRestarts.removeFirst()
            if running.contains(where: { $0.worktreePath == next.path }), canStart(next.path) {
                return startEnvironment(next.path, setup: next.setup)
            }
        }
    }

    /// Starts `path` now, or once the start or stop in progress is done.
    private func restart(_ path: String, setup: Bool = false) {
        if canStart(path) { return startEnvironment(path, setup: setup) }
        if let index = pendingRestarts.firstIndex(where: { $0.path == path }) {
            pendingRestarts[index].setup = pendingRestarts[index].setup || setup
        } else {
            pendingRestarts.append((path, setup))
        }
    }

    /// `setup`: `yarn setup` instead of installing / building what changed (Fix).
    func startEnvironment(_ path: String, setup: Bool = false) {
        guard canStart(path) else { return }
        if !isMonorepo(path) { lastWorktreePath = path }
        // The start stops whatever else runs in the slot: a fix pulling there must not start again afterwards.
        let slot = isMonorepo(path)
        for other in fixing where other != path && isMonorepo(other) == slot {
            fixing.remove(other)
            startDetails[other] = nil
        }
        pendingRestarts.removeAll { $0.path != path && isMonorepo($0.path) == slot }
        busyEnvironment = path
        errorMessage = nil
        let store = store
        Task.detached {
            var message: String?
            do { try EnvironmentRunner.start(worktreePath: path, store: store, setup: setup) } catch { message = error.localizedDescription }
            let error = message
            await MainActor.run {
                self.busyEnvironment = nil
                self.errorMessage = error
                self.reload()
                self.pollEnvironment()
                self.startPendingRestart()
            }
        }
    }

    /// Also while the checkout's branch updates: a stopped environment is not restarted after the update, nor fixed.
    func stopEnvironment(_ path: String) {
        guard busyEnvironment == nil else { return }
        busyEnvironment = path
        pendingRestarts.removeAll { $0.path == path }
        fixing.remove(path)
        startDetails[path] = nil
        let store = store
        Task.detached {
            EnvironmentRunner.stop(path: path, store: store)
            await MainActor.run {
                self.busyEnvironment = nil
                self.reload()
                self.pollEnvironment()
                self.startPendingRestart()
            }
        }
    }

    // MARK: Branch updates

    /// Checkouts whose branch is being updated.
    var updatingBranch: Set<String> = []
    /// What the last update of a checkout did, shown next to its button for a few seconds.
    var branchNotes: [String: BranchNote] = [:]

    struct BranchNote: Equatable {
        let id = UUID()
        var text: String
        var isError = false
    }

    /// Pulls the latest commits of the checkout's branch (or its PR), then restarts its environment if it runs. The
    /// start rebuilds what the pull changed.
    func updateBranch(_ path: String, replacing: BranchUpdate.Divergence? = nil) {
        guard !updatingBranch.contains(path) else { return }
        updatingBranch.insert(path)
        branchNotes[path] = nil
        let pr = prNumber(for: path)
        let login = me
        let store = store
        Task.detached {
            let outcome = BranchUpdate.run(at: path, prNumber: pr, replacing: replacing, login: login)
            if case .updated(let from, _, _) = outcome {
                EnvironmentRunner.recordBuildIfUnknown(of: path, at: from, store: store)
            }
            await MainActor.run { self.finishUpdate(path, outcome) }
        }
    }

    private func finishUpdate(_ path: String, _ outcome: BranchUpdate.Outcome) {
        updatingBranch.remove(path)
        switch outcome {
        case .upToDate:
            showNote("Already up to date", for: path)
        case .updated:
            refreshWorktrees()
            if running.contains(where: { $0.worktreePath == path }) {
                showNote("Updated, restarting", for: path)
                restart(path)
            } else {
                showNote("Updated", for: path)
            }
        case .diverged(let divergence):
            Task { @MainActor in
                if self.confirmReplace(divergence, at: path) { self.updateBranch(path, replacing: divergence) }
            }
        case .failed(let message):
            showNote(message, for: path, isError: true)
        }
    }

    /// Only used to update a detached checkout, which has no branch to follow.
    private func prNumber(for path: String) -> Int? {
        worktrees.first { $0.path == path }.flatMap { primaryTask(for: $0)?.prNumber ?? $0.prNumberFromName }
    }

    // MARK: Fix

    /// Crashed environments pulling their latest changes before they start again with `yarn setup`.
    var fixing: Set<String> = []

    /// For an environment that crashed or could not start: pulls the latest changes like Update branch (the monorepo
    /// too), then starts again after a clean `yarn setup`. Stop cancels it.
    func fixEnvironment(_ path: String, replacing: BranchUpdate.Divergence? = nil) {
        guard canStart(path) else { return }
        fixing.insert(path)
        updatingBranch.insert(path)
        branchNotes[path] = nil
        errorMessage = nil
        updateStartDetails()
        let pr = prNumber(for: path)
        let login = me
        Task.detached {
            let outcome = BranchUpdate.run(at: path, prNumber: pr, replacing: replacing, login: login)
            await MainActor.run { self.finishFixPull(path, outcome) }
        }
    }

    private func finishFixPull(_ path: String, _ outcome: BranchUpdate.Outcome) {
        updatingBranch.remove(path)
        let stopped = fixing.remove(path) == nil
        startDetails[path] = nil
        switch outcome {
        case .diverged(let divergence):
            guard !stopped else { return }
            Task { @MainActor in
                if self.confirmReplace(divergence, at: path) { self.fixEnvironment(path, replacing: divergence) }
            }
            return
        case .updated:
            refreshWorktrees()
            showNote("Updated", for: path)
        case .upToDate:
            break
        case .failed(let message):
            // Nothing pulled (offline, staged changes, a rebase…): the setup still runs on the code at hand.
            showNote(message, for: path, isError: true)
        }
        if !stopped { restart(path, setup: true) }
    }

    private func showNote(_ text: String, for path: String, isError: Bool = false) {
        let note = BranchNote(text: text, isError: isError)
        branchNotes[path] = note
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(isError ? 15 : 5))
            if self.branchNotes[path] == note { self.branchNotes[path] = nil }
        }
    }

    /// The new version lacks commits the checkout has: a force-push of the PR (fine to follow) or local commits.
    private func confirmReplace(_ divergence: BranchUpdate.Divergence, at path: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let name = (path as NSString).lastPathComponent
        let source = divergence.source.label
        let commits = divergence.commits == 1 ? "1 commit" : "\(divergence.commits) commits"
        let alert = NSAlert()
        let update: NSButton
        if divergence.mine == 0 {
            alert.messageText = "Update \(name)?"
            alert.informativeText = "\(name) has \(commits) that \(source) does not, none of them yours. Updating drops "
                + "them from the branch. Uncommitted changes are kept."
            update = alert.addButton(withTitle: "Update")
        } else {
            alert.alertStyle = .warning
            let yours = divergence.mine.map { $0 == divergence.commits ? " They are yours." : " \($0) of them are yours." } ?? ""
            alert.messageText = "Drop local commits from \(name)?"
            alert.informativeText = "\(name) has \(commits) that \(source) does not.\(yours) Updating drops them from the "
                + "branch; git can still recover them for a few weeks. Uncommitted changes are kept."
            update = alert.addButton(withTitle: "Drop and update")
            update.hasDestructiveAction = true
        }
        // Return must not drop commits.
        update.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: Opening things

    func open(_ url: URL?) {
        if let url { NSWorkspace.shared.open(url) }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    func open(_ path: String, with app: Opener) {
        guard let appURL = app.appURL else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openLog(_ path: String, process: String) {
        NSWorkspace.shared.open(EnvironmentRunner.logURL(for: path, process: process))
    }
}

enum Opener: String, CaseIterable, Identifiable {
    case cursor = "Cursor"
    case vscode = "Visual Studio Code"
    case warp = "Warp"
    case terminal = "Terminal"

    var id: String { rawValue }

    var appURL: URL? {
        let candidates = ["/Applications/\(rawValue).app", "/System/Applications/Utilities/\(rawValue).app"]
        return candidates.map(URL.init(fileURLWithPath:)).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var available: [Opener] { allCases.filter { $0.appURL != nil } }
}

enum SyncLog {
    static let url = EnvironmentRunner.logDirectory.appendingPathComponent("sync.log")

    static func write(_ line: String) {
        let entry = "\(ISO8601DateFormatter().string(from: .now)) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? Data(entry.utf8).write(to: url)
        }
    }
}

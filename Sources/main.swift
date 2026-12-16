import AppKit
import CoreServices
import CoreText

// MARK: - Session state model (written by hooks/ccglance-hook.js)

struct AgentTask: Codable {
    var id: String?          // tool_use_id (correlation key; must survive re-encoding)
    var description: String?
    var type: String?       // subagent_type ("Explore", "general-purpose", …)
    var startedAt: Double?
}

struct BackgroundTask: Codable {
    var id: String?          // tool_use_id of the Bash call that started it
    var taskId: String?      // background shell id from the tool response
    var description: String? // tool description, falling back to the command
    var startedAt: Double?
    var kind: String?        // "monitor" for Monitor watches, "cron" for scheduled prompts; nil for shell commands
    var fireAt: Double?      // cron rows only: next scheduled fire time (epoch seconds)
    var recurring: Bool?     // cron rows only: fires on every match rather than once
}

struct PRInfo: Codable {
    var number: Int?
    var state: String?    // "OPEN" | "MERGED" | "CLOSED"
    var isDraft: Bool?
    var mergeable: String?  // "MERGEABLE" | "CONFLICTING" | "UNKNOWN" (optional: older hooks lack it)
    var url: String?
    var checkedAt: Double?
}

struct HostInfo: Codable {
    var bundleId: String?        // __CFBundleIdentifier of the GUI ancestor
    var termProgram: String?     // TERM_PROGRAM ("Apple_Terminal" | "iTerm.app" | "vscode" | "tmux" | …)
    var itermSessionId: String?  // ITERM_SESSION_ID ("w0t2p0:<UUID>")
    var tty: String?             // "/dev/ttysNNN" (captured for Terminal.app only)
}

struct ProjectThread: Codable {
    var threadId: String?   // id of the thread's opening message, from the transcript relay
}

struct SessionState: Codable {
    var sessionId: String
    var project: String?
    var title: String?      // session name from the transcript (editable in Claude Desktop)
    var cwd: String?
    var status: String        // "thinking" | "tool" | "permission" | "idle"
    var tool: String?
    var message: String?
    var turnStartedAt: Double?
    var waitStartedAt: Double?  // set while a prompt awaits an answer, so the waiting row can time the wait alone (optional: older files lack it)
    var createdAt: Double?   // set once at SessionStart (optional: older files lack it)
    var updatedAt: Double
    var agents: [AgentTask]?  // running subagents (optional: older files lack it)
    var tasks: [BackgroundTask]?  // running background commands (optional: older files lack it)
    var pr: PRInfo?           // fetched via gh by the hook's --fetch-pr mode
    var prDismissed: [String]?  // URLs of the PRs dismissed in Claude Desktop (optional: older files lack it)
    var host: HostInfo?       // jump-to-session target (optional: older files lack it)
    var env: String?          // isolated-environment name (CLAUDE_CONFIG_DIR); recorded by the hook, not displayed
    var permissionMode: String?  // "plan" | "acceptEdits" | … (optional: older files lack it)
    var planApprovedAt: Double?  // set when the user approves a plan, cleared when a new plan cycle starts (optional: older hooks lack it)
    var parentSessionId: String?  // session that started this one in Claude Desktop (side session / task card); resolved by the app, not the hook
    var projectThread: ProjectThread?  // set when a Claude project thread started the session (optional: older files lack it)

    /// Claude Desktop gives every project-thread session this same title
    /// until it generates a real one, which often never happens — it names
    /// nothing, so it counts as no title. Mirrors the hook's constant.
    static let projectThreadPlaceholder = "Local session (from a project)"

    var hasTitle: Bool {
        guard let title, !title.isEmpty else { return false }
        return title != Self.projectThreadPlaceholder
    }
}

enum StateStore {
    static var sessionsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/ccglance/sessions", isDirectory: true)
    }

    /// Load all session files. Prunes files not updated for 12h (crashed sessions).
    static func load() -> [SessionState] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return []
        }
        let now = Date().timeIntervalSince1970
        var result: [SessionState] = []
        for url in files {
            guard url.pathExtension == "json" else {
                // .lock/.tmp residue from hook processes killed mid-write; live
                // ones never survive more than seconds, so an hour is safe
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantFuture
                if now - mtime.timeIntervalSince1970 > 3600 {
                    try? fm.removeItem(at: url)
                }
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(SessionState.self, from: data) else { continue }
            if now - state.updatedAt > 12 * 3600 {
                try? fm.removeItem(at: url)
                continue
            }
            result.append(state)
        }
        // Active sessions first, then by project name
        return result.sorted {
            let a = $0.status != "idle", b = $1.status != "idle"
            if a != b { return a }
            return ($0.project ?? "") < ($1.project ?? "")
        }
    }

    /// Look up the Desktop-app facts for a set of CLI session ids in a single
    /// store walk: the session title (editable in Claude Desktop) and the PRs
    /// dismissed there. Store layout:
    ///   ~/Library/Application Support/Claude/claude-code-sessions/<ws>/<x>/local_<id>.json
    ///   { "title": ..., "cliSessionId": ..., "bridgeSessionIds": [...],
    ///     "prs": [{ "url": "https://…/pull/25", "dismissed": true, ... }] }
    static var desktopStoreDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true)
    }

    /// All Desktop session stores: the default one plus one per
    /// claude-desktop-switcher profile. Isolated environments give the Desktop
    /// app its own user-data dir (profile.toml's desktop_user_data_dir, sibling
    /// desktop-data as fallback), so titles edited there never reach the
    /// default store. Mirrors desktopStoreRoots() in ccglance-hook.js.
    static func desktopStoreRoots() -> [URL] {
        let fm = FileManager.default
        var roots = [desktopStoreDir]
        let profilesDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".context-switcher-claude/profiles", isDirectory: true)
        guard let profiles = try? fm.contentsOfDirectory(
            at: profilesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return roots }
        for profile in profiles.sorted(by: { $0.path < $1.path }) {
            var dataDir: URL?
            if let toml = try? String(contentsOf: profile.appendingPathComponent("profile.toml"), encoding: .utf8) {
                for line in toml.split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("desktop_user_data_dir") else { continue }
                    // Take the first well-formed `desktop_user_data_dir = "…"`
                    // line, like the hook's regex: skip lookalike keys,
                    // missing `=`, and unterminated or empty quotes
                    let rest = trimmed.dropFirst("desktop_user_data_dir".count)
                        .drop(while: { $0 == " " || $0 == "\t" })
                    guard rest.first == "=" else { continue }
                    let quoted = rest.split(separator: "\"", omittingEmptySubsequences: false)
                    guard quoted.count >= 3, !quoted[1].isEmpty else { continue }
                    var value = String(quoted[1])
                    if value.hasPrefix("~/") {
                        value = fm.homeDirectoryForCurrentUser
                            .appendingPathComponent(String(value.dropFirst(2))).path
                    }
                    let url = value.hasPrefix("/")
                        ? URL(fileURLWithPath: value)
                        : profile.appendingPathComponent(value)
                    // A stale/bad value must fall through to the sibling guess below
                    if fm.fileExists(atPath: url.path) { dataDir = url }
                    break
                }
            }
            if dataDir == nil {
                let fallback = profile.appendingPathComponent("desktop-data", isDirectory: true)
                if fm.fileExists(atPath: fallback.path) { dataDir = fallback }
            }
            guard let dataDir else { continue }
            let root = dataDir.appendingPathComponent("claude-code-sessions", isDirectory: true)
            if fm.fileExists(atPath: root.path),
               !roots.contains(where: { $0.standardizedFileURL.path == root.standardizedFileURL.path }) {
                roots.append(root)
            }
        }
        return roots
    }

    /// What one Desktop store file knows about a session. Either half can be
    /// missing: a file may carry a title but no PRs, or PRs but no title yet.
    struct DesktopInfo {
        var title: String?
        var dismissedPRs: [String]?   // PR urls
        var parentSessionId: String?  // resolved CLI id of the spawning session (desktopInfo results only)
        var projectThread = false     // remoteControlSpawn.projectThreadChild: started from a Claude project thread
    }

    /// Store-side identity of one file: its own Desktop id ("local_<uuid>")
    /// and, for a session started from another one (side session or task
    /// card), the spawning session's Desktop id from `spawnedFrom`.
    struct DesktopLink {
        var localId: String?
        var parentLocalId: String?
    }

    /// Keep the dismissal list small and order-independent: it is compared on
    /// every store walk (a reordered `prs` must not look like a change) and
    /// rides along in a state file the app re-reads twice a second.
    private static let dismissedPRLimit = 32

    /// Parse one Desktop store file into the session ids it maps and the facts
    /// it carries. `prs` is read only when the key is present, so a store
    /// written before the Desktop app tracked PRs never blanks dismissals
    /// resolved from another file.
    private static func parseStoreFile(_ url: URL) -> (ids: [String], info: DesktopInfo, link: DesktopLink)? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var ids: [String] = []
        for key in ["cliSessionId", "sessionId", "id"] {
            if let v = obj[key] as? String { ids.append(v) }
        }
        if let bridged = obj["bridgeSessionIds"] as? [String] { ids += bridged }
        guard !ids.isEmpty else { return nil }
        var link = DesktopLink()
        link.localId = obj["sessionId"] as? String
        if let spawned = obj["spawnedFrom"] as? [String: Any],
           let parent = spawned["sessionId"] as? String, !parent.isEmpty, parent != link.localId {
            link.parentLocalId = parent
        }
        var info = DesktopInfo()
        if let raw = obj["title"] as? String {
            let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, title != SessionState.projectThreadPlaceholder { info.title = title }
        }
        if let spawn = obj["remoteControlSpawn"] as? [String: Any],
           (spawn["projectThreadChild"] as? Bool) == true {
            info.projectThread = true
        }
        // Closing a PR chip in Claude Desktop sets dismissed:true on its entry.
        // Keyed by url, not number: one session can move between repos, and the
        // url is what both sides always carry (the store entry and gh's output).
        if let prs = obj["prs"] as? [[String: Any]] {
            var urls: [String] = []
            for pr in prs where (pr["dismissed"] as? Bool) == true {
                guard let url = pr["url"] as? String, !urls.contains(url) else { continue }
                urls.append(url)
            }
            info.dismissedPRs = urls.suffix(dismissedPRLimit).sorted()
        }
        return (ids, info, link)
    }

    /// What a store walk remembers about one file, so the next walk re-parses
    /// only files whose (mtime, size) changed. The store is hundreds of MB of
    /// JSON (one file per Desktop session, ~450KB each, rarely pruned); parsing
    /// it whole on every walk built a >1GB object tree per pass, and the freed
    /// pages never fully returned to the OS — the footprint kept ~100MB of
    /// fragmented heap around for the life of the process. Keyed by path;
    /// touched only on refreshQueue.
    private struct StoreFileEntry {
        var mtime: Date
        var size: Int
        var ids: [String]      // empty when the file failed to parse
        var info: DesktopInfo
        var link: DesktopLink
    }
    private static var storeCache: [String: StoreFileEntry] = [:]

    /// Title and dismissals are resolved independently — each takes the newest
    /// file that actually carries it — so a fresher file missing one half can
    /// never blank what an older one still knows. `tracked` (every session
    /// with a state file) is what a spawning session's id may resolve to: the
    /// parent's store file lists several ids, and only the one the hooks
    /// write under can nest its children on the panel.
    static func desktopInfo(for sessionIds: Set<String>, tracked: Set<String>) -> [String: DesktopInfo] {
        dispatchPrecondition(condition: .onQueue(refreshQueue))
        var titles: [String: (value: String, mtime: Date)] = [:]
        var dismissed: [String: (value: [String], mtime: Date)] = [:]
        var parents: [String: (value: String, mtime: Date)] = [:]   // CLI id → parent's Desktop id
        var projectThreads = Set<String>()
        var idsByLocalId: [String: [String]] = [:]
        // Rebuilt from scratch each walk so deleted files drop out
        var nextCache: [String: StoreFileEntry] = [:]
        nextCache.reserveCapacity(storeCache.count)
        for root in desktopStoreRoots() {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            // One pool per file: JSONSerialization returns autoreleased trees,
            // and a dispatch block drains its pool only when it returns — the
            // whole store's worth of trees was alive at once before this.
            for case let url as URL in enumerator where url.pathExtension == "json" {
                autoreleasepool {
                    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    let mtime = values?.contentModificationDate ?? .distantPast
                    let size = values?.fileSize ?? -1
                    let path = url.path
                    let entry: StoreFileEntry
                    if values != nil, let cached = storeCache[path],
                       cached.mtime == mtime, cached.size == size {
                        entry = cached
                    } else if let (ids, info, link) = parseStoreFile(url) {
                        entry = StoreFileEntry(mtime: mtime, size: size, ids: ids, info: info, link: link)
                    } else {
                        // Remembered too, so an unparsable file (a foreign
                        // schema, a truncated write) isn't re-read every walk;
                        // a completed write changes mtime/size and re-parses.
                        entry = StoreFileEntry(mtime: mtime, size: size, ids: [], info: DesktopInfo(), link: DesktopLink())
                    }
                    // A file whose stat failed has nothing reliable to key
                    // it by — parsed every walk, as before
                    if values != nil { nextCache[path] = entry }
                    if let local = entry.link.localId {
                        idsByLocalId[local, default: []] += entry.ids
                    }
                    for id in entry.ids where sessionIds.contains(id) {
                        if entry.info.projectThread { projectThreads.insert(id) }
                        if let title = entry.info.title, titles[id] == nil || mtime > titles[id]!.mtime {
                            titles[id] = (title, mtime)
                        }
                        if let prs = entry.info.dismissedPRs, dismissed[id] == nil || mtime > dismissed[id]!.mtime {
                            dismissed[id] = (prs, mtime)
                        }
                        if let parent = entry.link.parentLocalId, parents[id] == nil || mtime > parents[id]!.mtime {
                            parents[id] = (parent, mtime)
                        }
                    }
                }
            }
        }
        storeCache = nextCache
        var result: [String: DesktopInfo] = [:]
        for (id, entry) in titles { result[id, default: DesktopInfo()].title = entry.value }
        for (id, entry) in dismissed { result[id, default: DesktopInfo()].dismissedPRs = entry.value }
        for id in projectThreads { result[id, default: DesktopInfo()].projectThread = true }
        // A parent the hooks don't track (closed, pruned, CLI-less) leaves the
        // child unresolved — it simply stays a top-level row
        for (id, entry) in parents {
            guard let parent = idsByLocalId[entry.value]?.first(where: { $0 != id && tracked.contains($0) })
            else { continue }
            result[id, default: DesktopInfo()].parentSessionId = parent
        }
        return result
    }

    /// Store walks are serialized: the launch sweep, FSEvents, the untitled
    /// poll and the menu can all fire at once, and a walk reads every store
    /// file — overlapping them only multiplies the I/O.
    private static let refreshQueue = DispatchQueue(label: "ccglance.desktop-info", qos: .utility)

    /// Off-main entry point for every caller. `completion` runs on the main
    /// queue once the state files are up to date.
    static func enqueueDesktopInfoRefresh(only: Set<String>? = nil, completion: (() -> Void)? = nil) {
        refreshQueue.async {
            refreshDesktopInfo(only: only)
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    /// One-shot catch-up for renames and PR dismissals made while the app was
    /// down. Scoped to the sessions that can actually change on screen — a PR
    /// icon to hide, a name still missing, or a Desktop session whose parent
    /// isn't resolved to a session on the panel (never resolved, or the parent
    /// restarted under a new id) — so a terminal-only launch with nothing
    /// pending walks no store at all. Any running Desktop session makes this a
    /// cold full walk, but the watcher's first callback would do the same walk
    /// moments later anyway. Delayed so it never races that callback for the
    /// same files.
    static func sweepDesktopInfoAtLaunch() {
        refreshQueue.asyncAfter(deadline: .now() + 3) {
            let sessions = load()
            let ids = Set(sessions.map { $0.sessionId })
            let targets = Set(sessions
                .filter {
                    $0.pr != nil || !$0.hasTitle
                        || ($0.host?.bundleId == HostJumper.claudeDesktopBundleId
                            && !($0.parentSessionId.map(ids.contains) ?? false))
                }
                .map { $0.sessionId })
            guard !targets.isEmpty else { return }
            refreshDesktopInfo(only: targets)
        }
    }

    /// Re-resolve the Desktop-side facts and persist them into the state files
    /// (hooks preserve the fields afterwards). Pass `only` to restrict to
    /// specific session ids.
    static func refreshDesktopInfo(only: Set<String>? = nil) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else { return }
        // State files are named <session_id>.json, so ids resolve without decoding
        let tracked = Set(files.filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent })
        let targets = only.map { tracked.intersection($0) } ?? tracked
        guard !targets.isEmpty else { return }
        persist(desktopInfo(for: targets, tracked: tracked))
    }

    /// Re-resolve the sessions referenced by specific store files
    /// (FSEvents-changed paths). Delegates to refreshDesktopInfo so the
    /// store-wide mtime-newest rule decides, exactly like the hook does — a
    /// touched stale file must not win over a fresher one just because it was
    /// touched. refreshDesktopInfo intersects with tracked sessions and returns
    /// early when none match, so changes to untracked sessions cost only the
    /// parse here.
    static func applyDesktopInfo(fromStoreFiles urls: [URL]) {
        var ids = Set<String>()
        for url in urls {
            autoreleasepool {
                guard let (fileIds, _, _) = parseStoreFile(url) else { return }
                ids.formUnion(fileIds)
            }
        }
        guard !ids.isEmpty else { return }
        enqueueDesktopInfoRefresh(only: ids)
    }

    private static func persist(_ info: [String: DesktopInfo]) {
        guard !info.isEmpty else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "json" {
            guard let found = info[url.deletingPathExtension().lastPathComponent] else { continue }
            // Read right before writing: resolving takes a while and hooks may
            // have rewritten (or removed) the file meanwhile — merge only the
            // resolved fields into the freshest state to keep the race window
            // tiny. Patch the raw JSON instead of re-encoding SessionState: the
            // hooks own fields this app doesn't model, and a round-trip drops
            // them.
            guard let data = try? Data(contentsOf: url),
                  var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            var changed = false
            if let title = found.title, obj["title"] as? String != title {
                obj["title"] = title
                changed = true
            }
            if let parent = found.parentSessionId, obj["parentSessionId"] as? String != parent {
                obj["parentSessionId"] = parent
                changed = true
            }
            // Only marks the session; the hook fills in the thread id (and
            // re-marks from the store itself, so a lost write heals)
            if found.projectThread, !(obj["projectThread"] is [String: Any]) {
                obj["projectThread"] = [String: Any]()
                changed = true
            }
            // The store is authoritative: an emptied list clears the field, so
            // un-dismissing in Claude Desktop brings the PR icon back
            if let dismissed = found.dismissedPRs {
                let current = obj["prDismissed"] as? [String]
                if dismissed.isEmpty {
                    if current != nil {
                        obj["prDismissed"] = nil
                        changed = true
                    }
                } else if current != dismissed {
                    obj["prDismissed"] = dismissed
                    changed = true
                }
            }
            guard changed, let out = try? JSONSerialization.data(withJSONObject: obj) else { continue }
            try? out.write(to: url, options: .atomic)
            // A hook's own read-modify-write can land between the read above and
            // this write. A lost title heals on the next turn boundary (the hook
            // re-resolves it), a lost dismissal or parent never does — the hook
            // doesn't read either from the Desktop store — so verify those and
            // retry once.
            let dismissed = found.dismissedPRs.flatMap { $0.isEmpty ? nil : $0 }
            guard dismissed != nil || found.parentSessionId != nil,
                  let fresh = try? Data(contentsOf: url),
                  var reread = (try? JSONSerialization.jsonObject(with: fresh)) as? [String: Any] else { continue }
            var lost = false
            if let dismissed, reread["prDismissed"] as? [String] != dismissed {
                reread["prDismissed"] = dismissed
                lost = true
            }
            if let parent = found.parentSessionId, reread["parentSessionId"] as? String != parent {
                reread["parentSessionId"] = parent
                lost = true
            }
            guard lost else { continue }
            if let retry = try? JSONSerialization.data(withJSONObject: reread) {
                try? retry.write(to: url, options: .atomic)
            }
        }
    }

    static func clearIdle() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let state = try? JSONDecoder().decode(SessionState.self, from: data),
               state.status == "idle" {
                try? fm.removeItem(at: url)
            }
        }
    }
}

// MARK: - Desktop store watcher

/// Watches the Claude Desktop session store with FSEvents so renames and PR
/// dismissals made in the Desktop app land on the panel immediately, without
/// waiting for the next hook turn boundary. Event-driven: zero cost while
/// nothing changes. The untitled-session poll in AppDelegate stays as a
/// fallback for dropped events.
final class DesktopStoreWatcher {
    private var stream: FSEventStreamRef?
    private var watchedPaths: [String] = []
    private let queue = DispatchQueue(label: "ccglance.desktop-watcher", qos: .utility)

    /// (Re)subscribe to every Desktop store root. Idempotent: a no-op while the
    /// root set is unchanged, so callers can invoke it periodically to pick up
    /// stores that appear after launch (new CSW profiles, first Desktop run).
    /// Returns true when a (re)subscription happened — events buffered in the
    /// old stream are lost across a restart, so the caller should follow up
    /// with a full refresh.
    @discardableResult
    func start() -> Bool {
        let paths = StateStore.desktopStoreRoots().map { $0.path }
        guard stream == nil || paths != watchedPaths else { return false }
        stop()
        watchedPaths = paths
        // The context retains self so an in-flight callback can never race a
        // deallocation; the stream holds the watcher alive until stop()
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<DesktopStoreWatcher>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<DesktopStoreWatcher>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<DesktopStoreWatcher>.fromOpaque(info).takeUnretainedValue()
            var mustRescan = false
            for i in 0..<count where flags[i] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                mustRescan = true
            }
            // paths is a CFArray of CFString (kFSEventStreamCreateFlagUseCFTypes)
            let all = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            watcher.handle(paths: all, mustRescan: mustRescan)
        }
        // 0.5s latency coalesces edit bursts into one callback
        guard let s = FSEventStreamCreate(
            nil, callback, &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        ) else { return false }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            return false
        }
        stream = s
        return true
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    private func handle(paths: [String], mustRescan: Bool) {
        if mustRescan {
            // Kernel dropped events — fall back to the full store walk
            StateStore.enqueueDesktopInfoRefresh()
            return
        }
        let changed = paths.filter { $0.hasSuffix(".json") }.map { URL(fileURLWithPath: $0) }
        if !changed.isEmpty {
            StateStore.applyDesktopInfo(fromStoreFiles: changed)
        }
    }
}

// MARK: - Theme

enum Theme {
    static let orange = NSColor(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0, alpha: 1)
    static let yellow = NSColor(red: 0xE8 / 255.0, green: 0xC4 / 255.0, blue: 0x4A / 255.0, alpha: 1)
    static let idle = NSColor.tertiaryLabelColor
    static let sparkFrames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    // PR state colors matching GitHub's dark palette (the panel appearance
    // is pinned to darkAqua in buildPanel, so no light variants are needed)
    static let prOpen = hex(0x3FB950)
    static let prMerged = hex(0xA371F7)
    static let prClosed = hex(0xF85149)
    static let prDraft = NSColor.tertiaryLabelColor

    // Permission-mode badge (plan); other modes reuse the colors above
    static let modePlan = hex(0x58A6FF)

    // Font Awesome 6 Free Solid glyphs (font bundled in Resources)
    static let faPullRequest = "\u{E13C}"   // code-pull-request
    static let faMerge = "\u{F387}"         // code-merge
    static let faHand = "\u{F256}"          // hand (waiting for input)
    static let faCheck = "\u{F00C}"         // check (plan approved)
    static func faFont(size: CGFloat) -> NSFont? {
        NSFont(name: "FontAwesome6Free-Solid", size: size)
    }

    private static func hex(_ rgb: Int) -> NSColor {
        NSColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1
        )
    }
}

// MARK: - Jump to session host
//
// The hook records which GUI app hosts each session (bundle id, tty, iTerm
// session id). The row's hover button resolves that into the most precise jump
// available: exact Terminal.app/iTerm2 tab via AppleScript, the cwd's window
// for VS Code-family editors, or plain app activation for everything else.

enum JumpTarget {
    case terminalTab(tty: String)                        // Terminal.app: select tab by tty
    case itermSession(uuid: String)                      // iTerm2: select session by id
    case editorWorkspace(bundleId: String, cwd: String)  // VS Code family: refocus the cwd window
    case claudeSession(sessionId: String)                // Claude Desktop: open the exact session
    case app(bundleId: String)                           // any other GUI host

    init?(session: SessionState) {
        guard let host = session.host else { return nil }
        // Under tmux the recorded tty belongs to the tmux pane, not a terminal
        // tab, so tab matching can never work — activate the app at best.
        if host.termProgram == "tmux" {
            guard let b = host.bundleId else { return nil }
            self = .app(bundleId: b)
            return
        }
        if host.bundleId == "com.apple.Terminal", let tty = host.tty {
            self = .terminalTab(tty: tty)
            return
        }
        if host.bundleId == "com.googlecode.iterm2", let raw = host.itermSessionId {
            // ITERM_SESSION_ID is "w0t2p0:<UUID>"; AppleScript's session id is the UUID
            let uuid = raw.split(separator: ":").last.map(String.init) ?? raw
            self = .itermSession(uuid: uuid)
            return
        }
        if host.termProgram == "vscode", let b = host.bundleId, let cwd = session.cwd {
            self = .editorWorkspace(bundleId: b, cwd: cwd)
            return
        }
        if host.bundleId == HostJumper.claudeDesktopBundleId {
            self = .claudeSession(sessionId: session.sessionId)
            return
        }
        guard let b = host.bundleId else { return nil }  // ssh / CLI-launched: no target
        self = .app(bundleId: b)
    }

    /// Hover-button label, e.g. "Open in Claude Desktop".
    var buttonTitle: String {
        "Open in " + appName
    }

    private var appName: String {
        switch self {
        case .terminalTab: return "Terminal"
        case .itermSession: return "iTerm2"
        case .claudeSession: return "Claude Desktop"
        case .editorWorkspace(let bundleId, _), .app(let bundleId):
            return Self.appName(forBundleId: bundleId)
        }
    }

    // Cached: rows recompute their target every 0.1s tick, and the
    // NSWorkspace lookup for unknown bundle ids hits the disk.
    private static var appNameCache: [String: String] = [:]

    private static func appName(forBundleId bundleId: String) -> String {
        if let cached = appNameCache[bundleId] { return cached }
        let name: String
        switch bundleId {
        case "com.apple.Terminal": name = "Terminal"
        case "com.googlecode.iterm2": name = "iTerm2"
        case "com.microsoft.VSCode": name = "VS Code"
        case "com.anthropic.claudefordesktop": name = "Claude Desktop"
        default:
            // Resolve e.g. Cursor/Ghostty from the app bundle on disk;
            // fall back to the last bundle-id component.
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                name = url.deletingPathExtension().lastPathComponent
            } else {
                name = bundleId.split(separator: ".").last.map(String.init) ?? bundleId
            }
        }
        appNameCache[bundleId] = name
        return name
    }
}

enum HostJumper {
    /// Serial so repeated clicks while the first-run automation consent dialog
    /// blocks an osascript child queue up instead of parking extra threads.
    private static let queue = DispatchQueue(label: "ccglance.jump", qos: .userInitiated)

    /// AppleScript can take 100ms+ (and the first-run automation consent
    /// dialog blocks the osascript child until answered) — never on main.
    static func jump(to target: JumpTarget) {
        queue.async {
            switch target {
            case .terminalTab(let tty):
                jumpScript(bundleId: "com.apple.Terminal", value: tty, script: """
                tell application "Terminal"
                    repeat with w in windows
                        repeat with t in tabs of w
                            if tty of t is "\(tty)" then
                                set selected tab of w to t
                                set index of w to 1
                            end if
                        end repeat
                    end repeat
                end tell
                """)
            case .itermSession(let uuid):
                jumpScript(bundleId: "com.googlecode.iterm2", value: uuid, script: """
                tell application "iTerm2"
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                if id of s is "\(uuid)" then
                                    select s
                                    select t
                                    select w
                                end if
                            end repeat
                        end repeat
                    end repeat
                end tell
                """)
            case .editorWorkspace(let bundleId, let cwd):
                openWorkspace(bundleId: bundleId, cwd: cwd)
            case .claudeSession(let sessionId):
                openClaudeSession(sessionId: sessionId)
            case .app(let bundleId):
                activate(bundleId: bundleId)
            }
        }
    }

    static let claudeDesktopBundleId = "com.anthropic.claudefordesktop"

    /// Claude Desktop keeps every session inside one window, so activation
    /// alone is a no-op when the app is already frontmost. Navigate to the
    /// existing desktop session; claude://resume is only a fallback because
    /// it imports a fresh untitled copy ("General coding session") instead
    /// of focusing the session the user is already running.
    private static func openClaudeSession(sessionId: String) {
        guard isRunning(claudeDesktopBundleId) else { return }
        if sessionId.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil {
            let link: String
            if let desktopId = desktopSessionId(forCliSessionId: sessionId) {
                if desktopId.hasPrefix("local_") {
                    // resume?session=<uuid> short-circuits when local_<uuid>
                    // already exists: no import, and it navigates in-app
                    // (SPA) instead of reloading the whole window.
                    link = "claude://resume?session=\(desktopId.dropFirst("local_".count))"
                } else {
                    link = "claude://claude.ai/claude-code-desktop/\(desktopId)"
                }
            } else {
                link = "claude://resume?session=\(sessionId)"
            }
            if let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            }
        }
        activate(bundleId: claudeDesktopBundleId)
    }

    /// Claude Desktop persists one JSON record per session under Application
    /// Support; each stores the CLI session id it wraps. Runs on the jump
    /// queue, only on click.
    private static func desktopSessionId(forCliSessionId cliId: String) -> String? {
        let root = ("~/Library/Application Support/Claude/claude-code-sessions" as NSString)
            .expandingTildeInPath
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return nil }
        var best: (id: String, score: Int, activity: Double)?
        for case let relPath as String in enumerator {
            guard relPath.hasSuffix(".json"),
                  let data = FileManager.default.contents(atPath: root + "/" + relPath),
                  let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  record["cliSessionId"] as? String == cliId,
                  let id = record["sessionId"] as? String,
                  id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
            else { continue }
            // Prefer the native session over an untitled resume-import copy
            // (whose id is always local_<cliId>), then unarchived, then the
            // most recently active.
            var score = 0
            if id != "local_\(cliId)" { score += 2 }
            if (record["isArchived"] as? Bool) != true { score += 1 }
            let activity = (record["lastActivityAt"] as? Double) ?? 0
            if best == nil || (score, activity) > (best!.score, best!.activity) {
                best = (id, score, activity)
            }
        }
        return best?.id
    }

    /// Runs the tab-selection script, then activates the app regardless of the
    /// outcome — a closed tab or a denied automation prompt still front the app.
    /// Never launches an app that has quit since the session started.
    private static func jumpScript(bundleId: String, value: String, script: String) {
        guard isRunning(bundleId) else { return }
        // Values come from our own hook, but they are interpolated into
        // AppleScript source — allowlist them so a corrupted state file
        // cannot inject script.
        if value.range(of: "^[A-Za-z0-9/_.:-]+$", options: .regularExpression) != nil {
            runOSAScript(script)
        }
        activate(bundleId: bundleId)
    }

    private static func openWorkspace(bundleId: String, cwd: String) {
        guard isRunning(bundleId) else { return }  // never launch an app that has quit
        // An already-open folder window is reused and focused; otherwise the
        // editor opens it. Same out-of-process reasoning as activate().
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-b", bundleId, cwd]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            activate(bundleId: bundleId)
            return
        }
        p.waitUntilExit()
        if p.terminationStatus != 0 { activate(bundleId: bundleId) }
    }

    /// Needs no automation permission — the universal fallback. Plain
    /// NSWorkspace/NSRunningApplication activation requests from this app are
    /// ignored by cooperative activation (the non-activating .accessory panel
    /// is never the active app), but explicitly yielding our activation claim
    /// to the target first makes its activate() honored.
    private static func activate(bundleId: String) {
        DispatchQueue.main.async {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else { return }
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: app)
                app.activate()
            } else {
                app.activate(options: [.activateIgnoringOtherApps])
            }
        }
    }

    private static func isRunning(_ bundleId: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    /// osascript child rather than NSAppleScript: NSAppleScript is main-thread
    /// bound, so the first-run consent dialog would freeze the panel. TCC
    /// attributes the child to ccglance (responsible process), so the app's
    /// usage description and consent entry apply.
    private static func runOSAScript(_ script: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return }
        p.waitUntilExit()
    }
}

enum CrabState {
    case working, permission, idle
}

// MARK: - Clawd (Claude Code crab mascot) — real frames from Clawd-CrabWalking.gif
// Frames come from m1ckc3s/claude-status-bar (MIT), see Sources/CrabFrames.swift.

final class ClawdView: NSView {
    static let topMargin: CGFloat = 30    // margin above the crab
    static let bottomMargin: CGFloat = 30 // margin below the crab

    private static let frames: [NSImage] = clawdCrabFramePNGs.compactMap {
        guard let data = Data(base64Encoded: $0) else { return nil }
        return NSImage(data: data)
    }

    var state: CrabState = .idle
    var frameIndex: Int = 0

    static var displaySize: NSSize {
        frames.first?.size ?? NSSize(width: 51, height: 36)
    }

    /// Idle frame as a menu bar template image (white on dark, black on light).
    /// Templates render by alpha only, so the dark eyes are knocked out to
    /// keep them as holes in the silhouette.
    static let menuBarIcon: NSImage? = {
        guard let tiff = frames.first?.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        let clear = NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 0)
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0, c.redComponent < 0.5 {
                    rep.setColor(clear, atX: x, y: y)
                }
            }
        }
        let height: CGFloat = 16
        let image = NSImage(size: NSSize(width: displaySize.width * height / displaySize.height, height: height))
        image.addRepresentation(rep)
        image.isTemplate = true
        return image
    }()

    override var intrinsicContentSize: NSSize {
        var s = Self.displaySize
        s.height += 4 // headroom for the permission bounce
        return s
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !Self.frames.isEmpty else { return }
        let image: NSImage
        let alpha: CGFloat
        var yOffset: CGFloat = 0

        switch state {
        case .working:
            image = Self.frames[frameIndex % Self.frames.count]
            alpha = 1.0
        case .permission:
            image = Self.frames[frameIndex % Self.frames.count]
            alpha = 1.0
            yOffset = frameIndex % 2 == 0 ? 0 : 3 // bounce while waiting
        case .idle:
            image = Self.frames[0]
            alpha = 1.0   // opaque — the translucent idle crab read as "see-through"
        }

        let size = Self.displaySize
        let x = (bounds.width - size.width) / 2
        image.draw(
            in: NSRect(x: x, y: yOffset, width: size.width, height: size.height),
            from: .zero, operation: .sourceOver, fraction: alpha
        )
    }
}

// MARK: - Project group header

final class GroupHeaderView: NSView {
    static let height: CGFloat = 24

    let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            // Bottom-aligned: the space above doubles as the gap between groups
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// stringValue/textColor setters don't short-circuit on an equal value: each
/// call invalidates the intrinsic size and re-measures the text, and the 0.1s
/// tick rewrites every label — most of them with what they already show.
extension NSTextField {
    func setText(_ value: String) {
        if stringValue != value { stringValue = value }
    }

    func setColor(_ value: NSColor) {
        if textColor != value { textColor = value }
    }
}

/// Jump button: accepts the first click even though the panel is never key,
/// and is recognized by RootView's cursor tracking to show a pointing hand.
final class HoverButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Display preferences

/// User-togglable visibility of row elements (context menu → Display).
/// Stored as "hide" flags so the missing-key default (false) shows everything.
enum DisplayPrefs {
    static let modeKey = "ccglanceHideModeBadge"
    static let planKey = "ccglanceHidePlanBadge"
    static let timeKey = "ccglanceHideElapsedTime"
    static let tasksKey = "ccglanceHideBackgroundTasks"

    static var hideMode: Bool { UserDefaults.standard.bool(forKey: modeKey) }
    static var hidePlan: Bool { UserDefaults.standard.bool(forKey: planKey) }
    static var hideTime: Bool { UserDefaults.standard.bool(forKey: timeKey) }
    static var hideTasks: Bool { UserDefaults.standard.bool(forKey: tasksKey) }
}

// MARK: - Session row view (table-style)

final class SessionRowView: NSView {
    static let height: CGFloat = 28
    /// Horizontal step per nesting level (sub-sessions under their parent);
    /// matches ChildRowView's tree glyph + spark offset so the columns line up
    static let indentStep: CGFloat = 20
    static let maxDepth = 3

    let treeGlyph = NSTextField(labelWithString: "└")   // shown on sub-session rows only
    let glyph = NSTextField(labelWithString: "")
    let projectLabel = NSTextField(labelWithString: "")
    let planBadge = NSTextField(labelWithString: "")    // green check icon after plan approval, until a new plan cycle starts
    let modeBadge = NSTextField(labelWithString: "")    // permission mode ("PLAN", "BYPASS", …)
    let rightLabel = NSTextField(labelWithString: "")   // elapsed time if available, otherwise status name
    // Last-applied permissionMode (diff guard); nil matches the initial empty
    // badge, so the first update is a correct no-op for mode-less sessions
    private var modeRaw: String?
    private var planShown: Bool?
    // Gap before the time only while the badge shows — a constant 6 on an
    // empty badge would widen the right-side gap for every mode-less row
    private var badgeGap: NSLayoutConstraint?
    private var planGap: NSLayoutConstraint?
    private let highlight = NSView()
    private let separator = NSBox()
    private let jumpButton = HoverButton()
    private var jumpTarget: JumpTarget?
    private var jumpTitle = ""
    private var hovering = false
    // Active only while the button shows: the text button is usually wider
    // than the right label, so the title must yield to it — but only then,
    // or the hidden button's width would squeeze titles permanently.
    private var titleClearsButton: NSLayoutConstraint?
    private var glyphLeading: NSLayoutConstraint?
    private var treeLeading: NSLayoutConstraint?

    /// Separator drawn only between rows (hidden on the last row)
    var showsSeparator: Bool = true {
        didSet { separator.isHidden = !showsSeparator }
    }

    /// Nesting level: 0 for a top-level session, 1+ for a session started
    /// from the one above it in Claude Desktop
    var depth: Int = 0 {
        didSet {
            guard depth != oldValue else { return }
            let level = CGFloat(min(max(depth, 0), Self.maxDepth))
            glyphLeading?.constant = 8 + level * Self.indentStep
            treeLeading?.constant = 8 + max(level - 1, 0) * Self.indentStep
            treeGlyph.isHidden = level == 0
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4

        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 4
        highlight.translatesAutoresizingMaskIntoConstraints = false
        addSubview(highlight)

        glyph.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        glyph.alignment = .center
        treeGlyph.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        treeGlyph.textColor = .tertiaryLabelColor
        treeGlyph.alignment = .center
        treeGlyph.isHidden = true
        projectLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        projectLabel.lineBreakMode = .byTruncatingTail
        rightLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        rightLabel.alignment = .right
        modeBadge.font = NSFont.systemFont(ofSize: 9, weight: .bold)
        planBadge.font = Self.faGlyphFont ?? NSFont.systemFont(ofSize: 11, weight: .bold)

        // Long session names must truncate with an ellipsis, never push the
        // right column: the name compresses first, the time/status never does.
        projectLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rightLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        modeBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        modeBadge.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        planBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        planBadge.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        for v in [treeGlyph, glyph, projectLabel, planBadge, modeBadge, rightLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }

        glyphLeading = glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        treeLeading = treeGlyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        NSLayoutConstraint.activate([
            highlight.leadingAnchor.constraint(equalTo: leadingAnchor),
            highlight.trailingAnchor.constraint(equalTo: trailingAnchor),
            highlight.topAnchor.constraint(equalTo: topAnchor),
            highlight.bottomAnchor.constraint(equalTo: bottomAnchor),

            treeLeading!,
            treeGlyph.widthAnchor.constraint(equalToConstant: 16),
            treeGlyph.centerYAnchor.constraint(equalTo: centerYAnchor),

            glyphLeading!,
            glyph.widthAnchor.constraint(equalToConstant: 16),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),

            // [icon][project] ......... [plan badge][mode badge][time or status name]
            projectLabel.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 8),
            projectLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            projectLabel.trailingAnchor.constraint(lessThanOrEqualTo: planBadge.leadingAnchor, constant: -8),

            planBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            modeBadge.centerYAnchor.constraint(equalTo: centerYAnchor),

            rightLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rightLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            rightLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 54),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        badgeGap = modeBadge.trailingAnchor.constraint(equalTo: rightLabel.leadingAnchor)
        badgeGap?.isActive = true
        planGap = planBadge.trailingAnchor.constraint(equalTo: modeBadge.leadingAnchor)
        planGap?.isActive = true

        // Hover-revealed jump button ("Open in <app>"). It swaps in for the
        // right label (same slot), so the row keeps its fixed height; the
        // session title truncates first, the button text never does.
        jumpButton.isBordered = false
        jumpButton.refusesFirstResponder = true
        jumpButton.toolTip = "Jump to this session's window"
        jumpButton.target = self
        jumpButton.action = #selector(jumpClicked)
        jumpButton.isHidden = true
        jumpButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        jumpButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        jumpButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(jumpButton)
        NSLayoutConstraint.activate([
            jumpButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            jumpButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        titleClearsButton = projectLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: jumpButton.leadingAnchor, constant: -8)

        // .inVisibleRect keeps the area glued to the row across resizes (no
        // updateTrackingAreas needed); .activeAlways is required because the
        // panel is non-activating and never the key window.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        refreshHoverUI()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        refreshHoverUI()
    }

    private func refreshHoverUI() {
        let show = hovering && jumpTarget != nil
        jumpButton.isHidden = !show
        rightLabel.isHidden = show
        planBadge.isHidden = show
        modeBadge.isHidden = show
        titleClearsButton?.isActive = show
    }

    @objc private func jumpClicked() {
        guard let target = jumpTarget else { return }
        HostJumper.jump(to: target)
    }

    func update(_ s: SessionState, sparkIndex: Int, now: TimeInterval) {
        // Rows are reused and re-mapped positionally each tick, so the jump
        // target must track whichever session is currently displayed here.
        jumpTarget = JumpTarget(session: s)
        let title = jumpTarget?.buttonTitle ?? ""
        if title != jumpTitle {
            jumpTitle = title
            jumpButton.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: Theme.orange,
            ])
        }
        refreshHoverUI()
        // The project name lives in the group header; the row shows the
        // session title (editable in Claude Desktop). While the title is
        // still being generated (fresh session) show a placeholder instead
        // of the raw id; fall back to the id once the grace period passes.
        let name: String
        if s.hasTitle {
            name = s.title!
        } else if let created = s.createdAt, now - created < 30 {
            name = "New session…"
        } else if s.projectThread != nil {
            // The thread's opening message names the row once the hook has
            // seen it in the transcript
            name = "Project thread"
        } else {
            name = "Session " + String(s.sessionId.prefix(8))
        }
        projectLabel.setText(name)

        func elapsedString(since start: Double?) -> String {
            guard let start else { return "" }
            let sec = max(0, Int(now - start))
            return sec >= 60 ? "\(sec / 60)m \(sec % 60)s" : "\(sec)s"
        }

        // Effective values fold the display prefs in, so a pref toggle changes
        // the compared value and the diff guard re-fires on the next tick
        let mode = DisplayPrefs.hideMode ? nil : s.permissionMode
        if mode != modeRaw {
            modeRaw = mode
            let badge = Self.modeBadgeInfo(mode)
            modeBadge.setText(badge.text)
            modeBadge.setColor(badge.color)
            modeBadge.toolTip = badge.text.isEmpty ? nil : "Permission mode: \(mode ?? "")"
            badgeGap?.constant = badge.text.isEmpty ? 0 : -6
        }

        let approved = !DisplayPrefs.hidePlan && s.planApprovedAt != nil
        if approved != planShown {
            planShown = approved
            planBadge.setText(approved
                ? (Self.faGlyphFont != nil ? Theme.faCheck : "✓") : "")
            planBadge.setColor(Theme.prOpen)
            planBadge.toolTip = approved ? "Plan approved" : nil
            planGap?.constant = approved ? -6 : 0
        }

        switch s.status {
        case "thinking", "tool":
            setGlyph(font: Self.systemGlyphFont, tooltip: nil)
            glyph.setText(Theme.sparkFrames[sparkIndex % Theme.sparkFrames.count])
            glyph.setColor(Theme.orange)
            // Elapsed time when available; fall back to status name when it isn't
            let elapsed = DisplayPrefs.hideTime ? "" : elapsedString(since: s.turnStartedAt)
            if elapsed.isEmpty {
                rightLabel.setText(s.status == "thinking" ? "Thinking…" : (s.tool ?? "Using tool"))
            } else {
                rightLabel.setText(elapsed)
            }
            rightLabel.setColor(.labelColor)
            highlight.layer?.backgroundColor = nil
        case "permission":
            // The hand glyph and the pulsing highlight carry the waiting state,
            // so the label is free to show elapsed time like the busy rows do.
            // The wait has a clock of its own, started when the prompt went up,
            // so this reads as the time since it appeared rather than the whole
            // turn (older hooks write no waitStartedAt — fall back to the turn).
            if let faFont = Self.faGlyphFont {
                setGlyph(font: faFont, tooltip: "Waiting for permission")
                glyph.setText(Theme.faHand)
            } else {
                setGlyph(font: Self.systemGlyphFont, tooltip: "Waiting for permission")
                glyph.setText("●")
            }
            glyph.setColor(Theme.yellow)
            rightLabel.setText(DisplayPrefs.hideTime
                ? "" : elapsedString(since: s.waitStartedAt ?? s.turnStartedAt))
            rightLabel.setColor(.labelColor)
            let pulse = 0.10 + 0.10 * (0.5 + 0.5 * sin(now * 4))
            highlight.layer?.backgroundColor = Theme.yellow.withAlphaComponent(pulse).cgColor
        default: // idle
            if let pr = prGlyph(for: s), let faFont = Self.faGlyphFont {
                setGlyph(font: faFont, tooltip: pr.tooltip)
                glyph.setText(pr.icon)
                glyph.setColor(pr.color)
            } else {
                setGlyph(font: Self.systemGlyphFont, tooltip: nil)
                glyph.setText("●")
                glyph.setColor(Theme.idle)
            }
            rightLabel.setText("Idle")
            rightLabel.setColor(.tertiaryLabelColor)
            highlight.layer?.backgroundColor = nil
        }
    }

    // The glyph font switches between the system font (dot/spark) and Font
    // Awesome (hand while waiting, PR icon while idle). Fonts are resolved
    // once — the FA lookup
    // runs after registration at launch — and reassigned only on change:
    // this runs on the 0.1s tick, and font/toolTip setters don't short-circuit.
    private static let systemGlyphFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let faGlyphFont = Theme.faFont(size: 11)

    private func setGlyph(font: NSFont, tooltip: String?) {
        if glyph.font != font { glyph.font = font }
        if glyph.toolTip != tooltip { glyph.toolTip = tooltip }
    }

    /// Badge text and color for the session's permission mode. Default (and
    /// missing — older hook versions) stays blank; unknown future modes show
    /// neutrally rather than disappearing.
    private static func modeBadgeInfo(_ mode: String?) -> (text: String, color: NSColor) {
        switch mode {
        case nil, "default": return ("", .clear)
        case "plan": return ("PLAN", Theme.modePlan)
        case "acceptEdits": return ("ACCEPT", Theme.prOpen)
        case "auto": return ("AUTO", Theme.yellow)
        case "dontAsk": return ("NO ASK", Theme.orange)
        case "bypassPermissions": return ("BYPASS", Theme.prClosed)
        case let m?: return (String(m.uppercased().prefix(8)), Theme.idle)
        }
    }

    /// Icon, color and tooltip for the session's PR state; nil falls back to
    /// the plain idle dot (no PR / unknown state).
    private func prGlyph(for s: SessionState) -> (icon: String, color: NSColor, tooltip: String)? {
        guard let pr = s.pr, let state = pr.state else { return nil }
        // Closing the PR chip in Claude Desktop hides it here too
        if let url = pr.url, s.prDismissed?.contains(url) == true { return nil }
        let icon: String
        let color: NSColor
        let label: String
        switch state {
        // Conflicts outrank draft/open: they need a hand before the PR can move.
        // GitHub computes mergeability asynchronously, so anything short of an
        // explicit CONFLICTING keeps the normal open/draft look.
        case "OPEN" where pr.mergeable == "CONFLICTING":
            (icon, color, label) = (Theme.faPullRequest, Theme.orange, "conflict")
        case "OPEN" where pr.isDraft == true:
            (icon, color, label) = (Theme.faPullRequest, Theme.prDraft, "draft")
        case "OPEN":
            (icon, color, label) = (Theme.faPullRequest, Theme.prOpen, "open")
        case "MERGED":
            (icon, color, label) = (Theme.faMerge, Theme.prMerged, "merged")
        case "CLOSED":
            (icon, color, label) = (Theme.faPullRequest, Theme.prClosed, "closed")
        default:
            return nil
        }
        let number = pr.number.map { "PR #\($0)" } ?? "PR"
        return (icon, color, "\(number) · \(label)")
    }
}

// MARK: - Child row view (running subagent or background command, indented under its session row)

/// The indented rows under a session, in display order: subagents first, then
/// background commands.
enum ChildRow {
    case agent(AgentTask)
    case command(BackgroundTask)

    static func all(of session: SessionState) -> [ChildRow] {
        if DisplayPrefs.hideTasks { return [] }
        return (session.agents ?? []).map { ChildRow.agent($0) }
            + (session.tasks ?? []).map { ChildRow.command($0) }
    }

    /// Row count without building the array (the 0.1s tick asks for it often)
    static func count(of session: SessionState) -> Int {
        DisplayPrefs.hideTasks ? 0 : (session.agents?.count ?? 0) + (session.tasks?.count ?? 0)
    }
}

// MARK: - Session tree (sub-sessions nested under the session that started them)

struct SessionEntry {
    let session: SessionState
    let depth: Int
}

enum SessionTree {
    /// Project groups in display order. A session started from another one in
    /// Claude Desktop follows its parent (and joins the parent's group even
    /// when its worktree resolves to another project); one whose parent isn't
    /// on the panel is a top-level row as before. `sessions` keeps its order
    /// among siblings.
    static func groups(_ sessions: [SessionState]) -> [(name: String, entries: [SessionEntry])] {
        let ids = Set(sessions.map { $0.sessionId })
        var children: [String: [SessionState]] = [:]
        var roots: [SessionState] = []
        for s in sessions {
            if let parent = s.parentSessionId, parent != s.sessionId, ids.contains(parent) {
                children[parent, default: []].append(s)
            } else {
                roots.append(s)
            }
        }
        var visited = Set<String>()
        func flatten(_ s: SessionState, depth: Int, into out: inout [SessionEntry]) {
            guard visited.insert(s.sessionId).inserted else { return }
            out.append(SessionEntry(session: s, depth: depth))
            for child in children[s.sessionId] ?? [] {
                flatten(child, depth: depth + 1, into: &out)
            }
        }
        var trees: [(root: SessionState, entries: [SessionEntry])] = []
        for root in roots {
            var entries: [SessionEntry] = []
            flatten(root, depth: 0, into: &entries)
            trees.append((root, entries))
        }
        // A parent cycle has no root to reach it from — show those flat
        // rather than dropping them
        for s in sessions where !visited.contains(s.sessionId) {
            var entries: [SessionEntry] = []
            flatten(s, depth: 0, into: &entries)
            trees.append((s, entries))
        }
        return Dictionary(grouping: trees) { $0.root.project ?? "\u{2014}" }
            .map { (name: $0.key, entries: $0.value.flatMap { $0.entries }) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }
}

final class ChildRowView: NSView {
    static let height: CGFloat = 24

    let treeGlyph = NSTextField(labelWithString: "└")
    let spark = NSTextField(labelWithString: "")
    let descLabel = NSTextField(labelWithString: "")
    let timeLabel = NSTextField(labelWithString: "")
    private let separator = NSBox()
    private var treeLeading: NSLayoutConstraint?

    var showsSeparator: Bool = false {
        didSet { separator.isHidden = !showsSeparator }
    }

    /// Nesting level of the owning session row (SessionRowView.depth)
    var depth: Int = 0 {
        didSet {
            guard depth != oldValue else { return }
            let level = CGFloat(min(max(depth, 0), SessionRowView.maxDepth))
            treeLeading?.constant = 8 + level * SessionRowView.indentStep
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)

        // Same font sizes as SessionRowView; dimmer colors keep the hierarchy
        treeGlyph.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        treeGlyph.textColor = .tertiaryLabelColor
        treeGlyph.alignment = .center
        spark.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        spark.textColor = Theme.orange
        spark.alignment = .center
        descLabel.font = NSFont.systemFont(ofSize: 12)
        descLabel.textColor = .secondaryLabelColor
        descLabel.lineBreakMode = .byTruncatingTail
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.alignment = .right

        // Same rule as SessionRowView: the description compresses first, the
        // elapsed time on the right never does.
        descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        separator.boxType = .separator
        separator.isHidden = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        for v in [treeGlyph, spark, descLabel, timeLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }

        treeLeading = treeGlyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        NSLayoutConstraint.activate([
            // Same column as the session row's glyph
            treeLeading!,
            treeGlyph.widthAnchor.constraint(equalToConstant: 16),
            treeGlyph.centerYAnchor.constraint(equalTo: centerYAnchor),

            spark.leadingAnchor.constraint(equalTo: treeGlyph.trailingAnchor, constant: 4),
            spark.widthAnchor.constraint(equalToConstant: 16),
            spark.centerYAnchor.constraint(equalTo: centerYAnchor),

            descLabel.leadingAnchor.constraint(equalTo: spark.trailingAnchor, constant: 5),
            descLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            descLabel.trailingAnchor.constraint(lessThanOrEqualTo: timeLabel.leadingAnchor, constant: -8),

            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            timeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ child: ChildRow, sparkIndex: Int, now: TimeInterval) {
        let name: String
        let startedAt: Double?
        var fireAt: Double? = nil
        var recurring = false
        switch child {
        case .agent(let agent):
            name = (agent.description?.isEmpty == false) ? agent.description!
                : (agent.type?.isEmpty == false) ? agent.type! : "agent"
            startedAt = agent.startedAt
        case .command(let task):
            let isCron = task.kind == "cron"
            let fallback = task.kind == "monitor" ? "monitor" : isCron ? "scheduled" : "command"
            name = (task.description?.isEmpty == false) ? task.description! : fallback
            startedAt = task.startedAt
            if isCron {
                fireAt = task.fireAt
                recurring = task.recurring == true
            }
        }
        descLabel.setText(name)
        if let fire = fireAt {
            // A scheduled prompt is waiting, not working: a still glyph instead
            // of the spinner, and the time counts down to the fire instead of
            // up from the start
            spark.setText(recurring ? "↻" : "◷")
            // Clamped: a corrupt fireAt must not trap the Int conversion
            let rem = Int(min(max(fire - now, -1), 1e9))
            if rem <= 0 {
                timeLabel.setText("due")
            } else if rem >= 86400 {
                timeLabel.setText("in \(rem / 86400)d \((rem % 86400) / 3600)h")
            } else if rem >= 3600 {
                timeLabel.setText("in \(rem / 3600)h \((rem % 3600) / 60)m")
            } else if rem >= 60 {
                timeLabel.setText("in \(rem / 60)m \(rem % 60)s")
            } else {
                timeLabel.setText("in \(rem)s")
            }
            return
        }
        spark.setText(Theme.sparkFrames[sparkIndex % Theme.sparkFrames.count])
        if let start = startedAt {
            let sec = max(0, Int(now - start))
            timeLabel.setText(sec >= 60 ? "\(sec / 60)m \(sec % 60)s" : "\(sec)s")
        } else {
            timeLabel.setText("")
        }
    }
}

// MARK: - Floating panel

final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Root view — shows ⇔ cursor over the resizable left/right edges

// The window server silently ignores NSCursor.set() from apps that are not
// frontmost, and this app is never frontmost (the panel is non-activating by
// design), so the tracking-area cursor logic below has no visible effect
// without this. The private-but-longstanding "SetsCursorInBackground"
// connection property tells the window server to honor our cursor sets anyway.
@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> UInt32

@_silgen_name("CGSSetConnectionProperty")
@discardableResult
private func CGSSetConnectionProperty(
    _ cid: UInt32, _ targetCID: UInt32, _ key: CFString, _ value: CFTypeRef
) -> Int32

private func enableCursorSettingInBackground() {
    let cid = CGSMainConnectionID()
    CGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
}

final class RootView: NSView {
    static let edgeWidth: CGFloat = 8

    // The panel never becomes key (it must not steal focus), so cursor rects
    // are never honored. Instead: track the mouse with .activeAlways +
    // .cursorUpdate and set the cursor manually on every event — which only
    // takes effect thanks to enableCursorSettingInBackground() above.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for ta in trackingAreas { removeTrackingArea(ta) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    private func applyCursor(for event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        if x <= Self.edgeWidth || x >= bounds.width - Self.edgeWidth {
            NSCursor.resizeLeftRight.set()
        } else if hoveredView(for: event) is HoverButton {
            // Cursor rects are never honored (the panel is never key), so the
            // pointing hand over jump buttons must be set manually here too.
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func hoveredView(for event: NSEvent) -> NSView? {
        // hitTest expects the point in the receiver's superview coordinates
        let p = superview?.convert(event.locationInWindow, from: nil)
            ?? convert(event.locationInWindow, from: nil)
        return hitTest(p)
    }

    override func cursorUpdate(with event: NSEvent) {
        applyCursor(for: event)
    }

    override func mouseEntered(with event: NSEvent) {
        applyCursor(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        applyCursor(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }
}

// Transparent strips over the left/right edges that implement the width
// resize themselves. The system resize band of a borderless .resizable
// window is narrower than the 8px zone the ⇔ cursor advertises, so
// .resizable is off and the drag is handled here — the cursor zone and the
// draggable zone are the same strips by construction.
final class ResizeHandleView: NSView {
    enum Edge { case left, right }
    private let edge: Edge
    private let minWidth: CGFloat
    private let maxWidth: CGFloat
    private var startFrame = NSRect.zero
    private var startMouseX: CGFloat = 0

    init(edge: Edge, minWidth: CGFloat, maxWidth: CGFloat) {
        self.edge = edge
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    // Opt out of move-by-window-background so the drag resizes instead of moves
    override var mouseDownCanMoveWindow: Bool { false }

    // NSEvent.mouseLocation is already in global screen coordinates —
    // converting event.locationInWindow would go stale mid-drag because our
    // own setFrame moves the window between events on left-edge drags.
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        startFrame = window.frame
        startMouseX = NSEvent.mouseLocation.x
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let dx = NSEvent.mouseLocation.x - startMouseX
        // Start from the current frame: the content-height tick may adjust
        // y/height mid-drag, and only x/width belong to this drag.
        var f = window.frame
        switch edge {
        case .right:
            f.size.width = max(minWidth, min(maxWidth, startFrame.width + dx))
            f.origin.x = startFrame.origin.x
        case .left:
            f.size.width = max(minWidth, min(maxWidth, startFrame.width - dx))
            f.origin.x = startFrame.maxX - f.width
        }
        NSCursor.resizeLeftRight.set()  // mouseMoved pauses during drags
        window.setFrame(f, display: true)
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var panel: StatusPanel!
    private var crab: ClawdView!
    private var stack: NSStackView!
    private var emptyLabel: NSTextField!
    private var updateBanner: NSButton!
    private var updateMenuItem: NSMenuItem!
    private let updateChecker = UpdateChecker()
    private var rows: [SessionRowView] = []
    private var childRows: [ChildRowView] = []
    private var groupHeaders: [GroupHeaderView] = []
    private var lastSignature = ""
    private var animTimer: Timer?
    private var tickCount = 0
    private var sparkIndex = 0
    private var crabFrame = 0
    private var sessions: [SessionState] = []
    private var isRefreshingUntitled = false
    private var prFetchAttempts: [String: Double] = [:]   // sessionId → last --fetch-pr spawn
    private let desktopWatcher = DesktopStoreWatcher()
    private var lastProfilesMtime: Date?   // claude-desktop-switcher profiles dir, for hook catch-up
    private var installerInFlight = false

    private let defaultWidth: CGFloat = 300
    private let minWidth: CGFloat = 220
    private let maxWidth: CGFloat = 900
    private let originKey = "ccglancePanelOrigin"
    private let widthKey = "ccglancePanelWidth"
    private let hiddenKey = "ccglancePanelHidden"
    private lazy var panelHidden = UserDefaults.standard.bool(forKey: hiddenKey)
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Font Awesome glyphs are used for the waiting-row hand and idle-row PR status icons
        if let fontURL = Bundle.main.url(forResource: "Font Awesome 6 Free-Solid-900", withExtension: "otf") {
            CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
        }
        try? FileManager.default.createDirectory(
            at: StateStore.sessionsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Run on every launch: idempotent, and re-copies the hook script so the
        // deployed copy in ~/.claude/ccglance/hooks/ always matches this build.
        runInstaller()
        // Record the profiles-dir baseline now, not on the first 60s tick — a
        // profile created in that window would otherwise be absorbed into the
        // baseline and never get its hooks.
        catchUpNewEnvironments()
        buildPanel()

        // Entering another app's full-screen space drops the panel behind it —
        // re-assert the front order once the new space has settled.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, !self.panelHidden else { return }
            self.panel?.orderFrontRegardless()
        }

        // Unplugging a display leaves the panel stranded outside the desktop
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.moveOnScreenIfNeeded()
        }

        updateChecker.onUpdateAvailable = { [weak self] release in
            self?.showUpdateAvailable(release)
            // Install automatically; failures keep the banner for a manual retry
            self?.updateChecker.installAvailableUpdate(interactive: false)
        }
        updateChecker.onPhaseChange = { [weak self] phase in
            self?.showUpdatePhase(phase)
        }
        updateChecker.start()

        // Pick up session renames and PR dismissals made in Claude Desktop as
        // they happen; sweep once for what changed while the app was down
        desktopWatcher.start()
        StateStore.sweepDesktopInfoAtLaunch()

        // 0.1s: crab animation; sessions reloaded every 0.5s
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(animTimer!, forMode: .common)
        sessions = StateStore.load()
        tick()
    }

    private func buildPanel() {
        let savedWidth = UserDefaults.standard.double(forKey: widthKey)
        let width = savedWidth >= minWidth ? min(savedWidth, maxWidth) : defaultWidth
        panel = StatusPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        // Must come AFTER isFloatingPanel: setting that flag rewrites the window
        // level to .floating (3), which leaves the panel underneath full-screen
        // apps and other status-level windows.
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        enableCursorSettingInBackground()

        // Frosted-glass background as a SIBLING underneath the content, not as the
        // content's parent: subviews of NSVisualEffectView get macOS "vibrancy"
        // compositing, which blends text/images with the background and makes the
        // whole view look see-through. With the blur underneath and content in a
        // plain view on top, only the background is translucent.
        panel.acceptsMouseMovedEvents = true

        let root = RootView()
        root.wantsLayer = true
        root.layer?.cornerRadius = 12
        root.layer?.masksToBounds = true
        // Hairline border so the panel edge reads against dark backgrounds
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        panel.contentView = root
        // Fix appearance so text is always solid white on the dark glass —
        // in light mode labelColor would otherwise be near-black and sink into
        // the dark blur, which reads as "the content is transparent".
        panel.appearance = NSAppearance(named: .darkAqua)

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.state = .active
        blur.blendingMode = .behindWindow
        blur.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(blur)

        // Dark tint over the blur: dials the background translucency down so
        // what's behind the panel only faintly shows through.
        let tint = NSView()
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        tint.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tint)

        let effect = NSView()   // content layer — keeps the name used below
        effect.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(effect)

        for v in [blur, tint, effect] {
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: root.topAnchor),
                v.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                v.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }

        crab = ClawdView()
        crab.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(crab)

        stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)

        emptyLabel = NSTextField(labelWithString: "No active sessions")
        emptyLabel.font = NSFont.systemFont(ofSize: 11)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(emptyLabel)

        // Update banner — hidden until a newer release is found; click installs it
        updateBanner = NSButton(title: "", target: self, action: #selector(installUpdate))
        updateBanner.isBordered = false
        updateBanner.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        updateBanner.contentTintColor = Theme.orange
        updateBanner.isHidden = true
        updateBanner.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(updateBanner)

        NSLayoutConstraint.activate([
            crab.topAnchor.constraint(equalTo: effect.topAnchor, constant: ClawdView.topMargin),
            crab.centerXAnchor.constraint(equalTo: effect.centerXAnchor),

            stack.topAnchor.constraint(equalTo: crab.bottomAnchor, constant: ClawdView.bottomMargin),
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -6),

            emptyLabel.topAnchor.constraint(equalTo: crab.bottomAnchor, constant: ClawdView.bottomMargin + 2),
            emptyLabel.centerXAnchor.constraint(equalTo: effect.centerXAnchor),

            updateBanner.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -6),
            updateBanner.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
        ])

        // Context menu (right click) — version block first
        let menu = NSMenu()
        let versionItem = menu.addItem(
            withTitle: "ccglance v\(UpdateChecker.currentVersion)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        updateMenuItem = menu.addItem(withTitle: "", action: #selector(installUpdate), keyEquivalent: "")
        updateMenuItem.isHidden = true
        menu.addItem(withTitle: "Check for updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Refresh session names", action: #selector(refreshDesktopInfo), keyEquivalent: "")
        menu.addItem(withTitle: "Clear finished sessions", action: #selector(clearIdle), keyEquivalent: "")
        menu.addItem(withTitle: "Reinstall Claude Code hooks", action: #selector(reinstallHooks), keyEquivalent: "")
        menu.addItem(.separator())
        let displayItem = menu.addItem(withTitle: "Display", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        for (title, key) in [
            ("Show permission mode", DisplayPrefs.modeKey),
            ("Show plan check", DisplayPrefs.planKey),
            ("Show elapsed time", DisplayPrefs.timeKey),
            ("Show background tasks", DisplayPrefs.tasksKey),
        ] {
            let item = displayMenu.addItem(
                withTitle: title, action: #selector(toggleDisplayPref(_:)), keyEquivalent: "")
            item.representedObject = key
            item.state = UserDefaults.standard.bool(forKey: key) ? .off : .on
            item.target = self  // the top-level target loop below doesn't reach submenu items
        }
        displayItem.submenu = displayMenu
        menu.addItem(.separator())
        menu.addItem(withTitle: "Hide panel", action: #selector(hidePanel), keyEquivalent: "")
        menu.addItem(withTitle: "Quit ccglance", action: #selector(quit), keyEquivalent: "")
        for item in menu.items { item.target = self }
        effect.menu = menu

        // Edge resize handles — added last so they sit above the content
        for edge in [ResizeHandleView.Edge.left, .right] {
            let handle = ResizeHandleView(edge: edge, minWidth: minWidth, maxWidth: maxWidth)
            handle.menu = menu  // keep the right-click menu working over the edges
            handle.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(handle)
            NSLayoutConstraint.activate([
                handle.topAnchor.constraint(equalTo: root.topAnchor),
                handle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                handle.widthAnchor.constraint(equalToConstant: RootView.edgeWidth),
                edge == .left
                    ? handle.leadingAnchor.constraint(equalTo: root.leadingAnchor)
                    : handle.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }

        restoreOrigin()
        if panelHidden {
            showStatusItem()
        } else {
            panel.orderFrontRegardless()
        }
    }

    // MARK: Tick

    private func tick() {
        tickCount += 1
        let now = Date().timeIntervalSince1970

        // Reload session files every 0.5s; animate every 0.1s
        if tickCount % 5 == 0 {
            sessions = StateStore.load()
        }
        if tickCount % 3 == 0 { sparkIndex += 1 }

        // Refresh PR status every 15s so merges/closes done outside a session
        // show up without waiting for the next turn boundary; sessions idle
        // for a while are throttled down inside refreshPRStatuses()
        if tickCount % 150 == 0 { refreshPRStatuses() }

        // Hooks for claude-desktop-switcher environments created while the app
        // is running: watch the profiles dir mtime (changes on entry add/remove)
        // and re-run the idempotent installer. One stat per minute, none for
        // non-CSW users (the dir doesn't exist).
        if tickCount % 600 == 0 {
            catchUpNewEnvironments()
            // Desktop stores that appeared after launch (new CSW profile,
            // first Desktop run in one): resubscribe the FSEvents watcher.
            // No-op while the root set is unchanged; after a restart, sweep
            // once for renames that slipped through the resubscribe window.
            if desktopWatcher.start() {
                StateStore.enqueueDesktopInfoRefresh()
            }
        }

        // Fresh sessions start without a title (Claude Desktop generates it a
        // few seconds after the first prompt, but hooks only re-resolve it on
        // turn boundaries). Poll the Desktop store every 2s for recently
        // created untitled sessions so the name lands mid-turn. Capped at 5min
        // so sessions that never get a title stop triggering the store walk.
        if tickCount % 20 == 0, !isRefreshingUntitled {
            let untitled = Set(sessions.compactMap { s -> String? in
                guard !s.hasTitle,
                      let created = s.createdAt, now - created < 300 else { return nil }
                return s.sessionId
            })
            if !untitled.isEmpty {
                isRefreshingUntitled = true
                StateStore.enqueueDesktopInfoRefresh(only: untitled) { [weak self] in
                    self?.isRefreshingUntitled = false
                }
            }
        }

        // Hidden: skip all view work
        if panelHidden { return }

        // Group sessions by project (directory name), sub-sessions under their parent
        let grouped = SessionTree.groups(sessions)

        // Rebuild views only when the group structure (or child row counts) changes;
        // depth is applied on every update, so it stays out of the signature
        let signature = grouped.map { group in
            let childCounts = group.entries
                .map { String(ChildRow.count(of: $0.session)) }
                .joined(separator: ",")
            return "\(group.name)#\(group.entries.count)#\(childCounts)"
        }.joined(separator: "|")
        if signature != lastSignature {
            lastSignature = signature
            for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
            groupHeaders = []
            rows = []
            childRows = []
            for group in grouped {
                let header = GroupHeaderView(frame: .zero)
                header.label.stringValue = group.name
                header.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(header)
                NSLayoutConstraint.activate([
                    header.heightAnchor.constraint(equalToConstant: GroupHeaderView.height),
                    header.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                    header.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
                ])
                groupHeaders.append(header)
                for entry in group.entries {
                    let row = SessionRowView(frame: .zero)
                    row.translatesAutoresizingMaskIntoConstraints = false
                    stack.addArrangedSubview(row)
                    NSLayoutConstraint.activate([
                        row.heightAnchor.constraint(equalToConstant: SessionRowView.height),
                        row.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                        row.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
                    ])
                    rows.append(row)
                    for _ in 0..<ChildRow.count(of: entry.session) {
                        let childRow = ChildRowView(frame: .zero)
                        childRow.translatesAutoresizingMaskIntoConstraints = false
                        stack.addArrangedSubview(childRow)
                        NSLayoutConstraint.activate([
                            childRow.heightAnchor.constraint(equalToConstant: ChildRowView.height),
                            childRow.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                            childRow.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
                        ])
                        childRows.append(childRow)
                    }
                }
            }
        }
        var rowIndex = 0
        var childRowIndex = 0
        for group in grouped {
            for (j, entry) in group.entries.enumerated() {
                guard rowIndex < rows.count else { break }
                rows[rowIndex].depth = entry.depth
                rows[rowIndex].update(entry.session, sparkIndex: sparkIndex, now: now)
                let children = ChildRow.all(of: entry.session)
                // border after every visual row except the group's last one
                let isLastInGroup = j == group.entries.count - 1
                rows[rowIndex].showsSeparator = !children.isEmpty || !isLastInGroup
                for (k, child) in children.enumerated() {
                    guard childRowIndex < childRows.count else { break }
                    childRows[childRowIndex].depth = entry.depth
                    childRows[childRowIndex].update(child, sparkIndex: sparkIndex, now: now)
                    childRows[childRowIndex].showsSeparator = !(isLastInGroup && k == children.count - 1)
                    childRowIndex += 1
                }
                rowIndex += 1
            }
        }
        emptyLabel.isHidden = !sessions.isEmpty

        // Crab reflects the most urgent status; walk animation runs while working
        let newState: CrabState
        if sessions.contains(where: { $0.status == "permission" }) {
            newState = .permission
        } else if sessions.contains(where: { $0.status == "thinking" || $0.status == "tool" }) {
            newState = .working
        } else {
            newState = .idle
        }
        crab.state = newState
        if newState == .working {
            crabFrame += 1                                   // 0.1s per frame — full walk cycle
        } else if newState == .permission, tickCount % 3 == 0 {
            crabFrame += 1                                   // slower bounce
        }
        crab.frameIndex = crabFrame
        crab.needsDisplay = true

        // Height follows content; width is the user's (horizontal resize only).
        let crabArea = ClawdView.topMargin + crab.intrinsicContentSize.height + ClawdView.bottomMargin
        let childCount = sessions.reduce(0) { $0 + ChildRow.count(of: $1) }
        var contentHeight: CGFloat = crabArea + (sessions.isEmpty
            ? 30
            : CGFloat(grouped.count) * GroupHeaderView.height
                + CGFloat(sessions.count) * SessionRowView.height
                + CGFloat(childCount) * ChildRowView.height + 8)
        if !updateBanner.isHidden {
            contentHeight += 24  // room for the update banner at the bottom
        }
        let frame = panel.frame
        if abs(frame.height - contentHeight) > 0.5 {
            let topLeft = NSPoint(x: frame.origin.x, y: frame.origin.y + frame.height)
            panel.setFrame(
                NSRect(x: topLeft.x, y: topLeft.y - contentHeight, width: frame.width, height: contentHeight),
                display: true
            )
            // Transparent windows don't recompute their shadow on content
            // changes; without this the drop shadow goes stale or vanishes
            panel.invalidateShadow()
        }
    }

    // MARK: Window position persistence

    func windowDidMove(_ notification: Notification) {
        let f = panel.frame
        // Save top-left so height changes don't drift the panel
        UserDefaults.standard.set([f.origin.x, f.origin.y + f.height], forKey: originKey)
    }

    func windowDidResize(_ notification: Notification) {
        let f = panel.frame
        UserDefaults.standard.set(Double(f.width), forKey: widthKey)
        // Resizing from the left edge moves the origin too
        UserDefaults.standard.set([f.origin.x, f.origin.y + f.height], forKey: originKey)
    }

    private func restoreOrigin() {
        if let arr = UserDefaults.standard.array(forKey: originKey) as? [Double], arr.count == 2 {
            let h = panel.frame.height
            panel.setFrameOrigin(NSPoint(x: arr[0], y: arr[1] - h))
        } else if let screen = NSScreen.main {
            let v = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: v.maxX - panel.frame.width - 20, y: v.maxY - 140))
        }
        moveOnScreenIfNeeded()
    }

    // A position saved on a display that is no longer attached (or left outside
    // the desktop by a resolution change) puts the panel off-screen, where it
    // only flashes into view during Mission Control / space transitions. Pull it
    // back whenever too little of it overlaps a screen.
    private func moveOnScreenIfNeeded() {
        let f = panel.frame
        let needed = NSSize(width: min(40, f.width), height: min(40, f.height))
        let visible = NSScreen.screens.contains { screen in
            let overlap = f.intersection(screen.visibleFrame)
            return overlap.width >= needed.width && overlap.height >= needed.height
        }
        guard !visible, let v = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        // setFrameOrigin fires windowDidMove, so the corrected spot is persisted
        panel.setFrameOrigin(NSPoint(
            x: min(max(f.minX, v.minX), max(v.maxX - f.width, v.minX)),
            y: min(max(f.minY, v.minY), max(v.maxY - f.height, v.minY))
        ))
    }

    // MARK: Hooks installer

    private lazy var nodePath: String? = Self.findNode()

    private static func findNode() -> String? {
        let candidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            return found
        }
        // Fall back to login-shell lookup
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v node"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        p.waitUntilExit()
        if let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty {
            return out
        }
        return nil
    }

    @discardableResult
    private func runInstaller() -> Bool {
        guard let resources = Bundle.main.resourcePath else { return false }
        let installer = resources + "/install.js"
        guard FileManager.default.fileExists(atPath: installer) else { return false }
        guard let nodePath = nodePath else {
            NSLog("ccglance: node not found; run install.js manually")
            return false
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [installer]
        try? proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    /// Re-run the installer when a claude-desktop-switcher profile appears or
    /// disappears, so environments created after launch get the hooks without
    /// waiting for an app restart. The launch-time run covers everything older;
    /// the first tick only records the baseline mtime.
    private func catchUpNewEnvironments() {
        let profilesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".context-switcher-claude/profiles").path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: profilesDir),
              let mtime = attrs[.modificationDate] as? Date else { return }
        guard let last = lastProfilesMtime else {
            lastProfilesMtime = mtime
            return
        }
        guard mtime != last, !installerInFlight else { return }
        installerInFlight = true
        lastProfilesMtime = mtime
        // runInstaller waits for the process; keep that off the 0.1s tick
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.runInstaller()
            DispatchQueue.main.async { self?.installerInFlight = false }
        }
    }

    /// Re-fetch PR status for idle sessions via the bundled hook's --fetch-pr
    /// mode. Fire-and-forget: results land in the session files and get picked
    /// up by the regular 0.5s poll. Called every 15s from tick() and by the
    /// manual Refresh action (force); hook events also refresh on
    /// Stop/SessionStart and right after PR-mutating tools. The periodic pass
    /// only polls sessions with a live PR — no-PR sessions are covered by the
    /// hooks, MERGED is irreversible — at 15s while the session saw a hook
    /// event within the last 30min (merges usually happen soon after a turn
    /// ends) and 60s after that, to keep the node/gh process churn minimal.
    private func refreshPRStatuses(force: Bool = false) {
        guard let resources = Bundle.main.resourcePath, let nodePath = nodePath else { return }
        let hook = resources + "/ccglance-hook.js"
        guard FileManager.default.fileExists(atPath: hook) else { return }
        let now = Date().timeIntervalSince1970
        let live = Set(sessions.map { $0.sessionId })
        prFetchAttempts = prFetchAttempts.filter { live.contains($0.key) }
        for s in sessions where s.status == "idle" {
            guard let cwd = s.cwd else { continue }
            if !force {
                guard let pr = s.pr, pr.state != "MERGED" else { continue }
                // Dismissed in Claude Desktop: nothing to show, nothing to poll
                if let url = pr.url, s.prDismissed?.contains(url) == true { continue }
                let throttle: Double = now - s.updatedAt < 1800 ? 12 : 55
                // Throttle on the last attempt, not just checkedAt: a failing
                // gh (offline, expired auth, rate-limited) never advances
                // checkedAt and would otherwise spawn node+gh on every pass
                let last = max(pr.checkedAt ?? 0, prFetchAttempts[s.sessionId] ?? 0)
                if now - last < throttle { continue }
            }
            prFetchAttempts[s.sessionId] = now
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: nodePath)
            proc.arguments = [hook, "--fetch-pr", s.sessionId, cwd]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
    }

    // MARK: Menu actions

    @objc private func refreshDesktopInfo() {
        // Off the main thread: the walk reads every Desktop store file
        StateStore.enqueueDesktopInfoRefresh { [weak self] in
            guard let self else { return }
            self.sessions = StateStore.load()
            self.refreshPRStatuses(force: true)
            self.tick()
        }
    }

    @objc private func clearIdle() { sessions = StateStore.clearAndReload(); tick() }

    // No explicit refresh: the 0.1s tick reads DisplayPrefs on every pass
    @objc private func toggleDisplayPref(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let hide = !UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(hide, forKey: key)
        sender.state = hide ? .off : .on
    }

    @objc private func reinstallHooks() { runInstaller() }

    // MARK: Hide / show

    @objc private func hidePanel() {
        panelHidden = true
        UserDefaults.standard.set(true, forKey: hiddenKey)
        panel.orderOut(nil)
        showStatusItem()
    }

    @objc private func showPanel() {
        panelHidden = false
        UserDefaults.standard.set(false, forKey: hiddenKey)
        statusItem?.isVisible = false
        lastSignature = ""  // rebuild rows; hover state went stale while ordered out
        tick()  // layout was skipped while hidden
        moveOnScreenIfNeeded()  // displays may have changed against the stale height
        panel.orderFrontRegardless()
    }

    /// Menu bar crab, visible only while the panel is hidden; clicking it
    /// brings the panel back without activating the app.
    private func showStatusItem() {
        // Kept and toggled rather than removed: removal drops the autosaved position
        if let item = statusItem {
            item.isVisible = true
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "ccglance"  // keep a Cmd-dragged position across hides
        if let button = item.button {
            button.image = ClawdView.menuBarIcon
            button.toolTip = "Show ccglance"
            button.setAccessibilityLabel("Show ccglance")
            button.target = self
            button.action = #selector(showPanel)
        }
        item.isVisible = true  // a persisted hidden state would otherwise stick
        statusItem = item
    }

    // Relaunching the app (Finder, Spotlight, `open`) also restores the panel —
    // a fallback when the menu bar item is pushed out of sight by the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if panelHidden { showPanel() }
        return false
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Updates

    private func showUpdateAvailable(_ release: UpdateChecker.Release) {
        updateBanner.title = "⬆ Update to v\(release.version)"
        updateBanner.isHidden = false
        updateBanner.isEnabled = true
        updateMenuItem.title = "Update to ccglance v\(release.version)…"
        updateMenuItem.isHidden = false
    }

    private func showUpdatePhase(_ phase: UpdateChecker.Phase) {
        switch phase {
        case .idle:
            if let release = updateChecker.available { showUpdateAvailable(release) }
        case .downloading:
            updateBanner.title = "⬇ Downloading update…"
            updateBanner.isEnabled = false
            updateMenuItem.isHidden = true
        case .installing:
            updateBanner.title = "Installing update…"
        case .failed(let message):
            // Disabled while .failed — installAvailableUpdate would ignore the
            // click anyway; re-enabled when the phase resets to .idle.
            updateBanner.title = "⚠ \(message)"
            updateBanner.isEnabled = false
        }
    }

    @objc private func installUpdate() {
        updateChecker.installAvailableUpdate()
    }

    @objc private func checkForUpdates() {
        updateChecker.check { [weak self] release in
            if let release {
                self?.showUpdateAvailable(release)
            } else {
                let alert = NSAlert()
                alert.messageText = "ccglance is up to date"
                alert.informativeText = "Version \(UpdateChecker.currentVersion) is the latest release."
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }
}

extension StateStore {
    static func clearAndReload() -> [SessionState] {
        clearIdle()
        return load()
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()

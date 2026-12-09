import Foundation

enum AssertionClassifier {

    private static let systemProcs: Set<String> = [
        "powerd", "WindowServer", "sharingd", "useractivityd",
        "apsd", "bluetoothd", "controlcenter", "loginwindow",
    ]

    private static let knownBrowsers: Set<String> = [
        "Arc", "Zen", "Google Chrome", "Chrome", "Safari", "Microsoft Edge",
        "Firefox", "Brave Browser", "Opera", "Vivaldi",
    ]

    // MARK: - Public

    /// Result of classifying ONE assertion: the row plus its stable identity key.
    /// `row.naturalBucket` is the automatic bucket; `row.bucket` already reflects
    /// any manual override.
    private struct Classified {
        let key: String
        let row: AssertionRow
    }

    /// Classify a single assertion into its natural bucket, identity and row,
    /// applying any manual override to the EFFECTIVE bucket. No show-system gate —
    /// callers apply that. Returns nil for nothing here (kept for symmetry/future).
    @MainActor
    private static func classify(_ a: PowerAssertion,
                                 ownPID: Int32,
                                 overrides: [String: Bucket]) -> Classified {
        let identity = AppIdentityResolver.identity(for: a)

        let bucket: Bucket
        let title: String
        let reason: String
        let bundleID: String?
        let iconBundleID: String?
        let sfFallback: String?
        var groupKey: String? = nil
        var groupNoun: String? = nil
        var sessionID: Int32? = nil
        var note: String? = nil
        // Stable identity anchor: survives PID death whenever the
        // assertion carried a BundlePath or the PID was live when resolved.
        // Caffeinate rows are identified by their command line, not an exec path.
        let executablePath: String? = a.ownerProcName == "caffeinate" ? nil : identity.executablePath

        if a.ownerProcName == "caffeinate" {
            // Attribute by WHO started it, via the process ancestry: your
            // manual holds stay under You, while a tool that spawns
            // caffeinate under the hood is credited to that tool under Apps.
            let origin = CaffeinateOrigin.classify(caffeinatePID: a.ownerPID,
                                                   command: identity.displayName)
            bucket = origin.bucket
            title = origin.title
            reason = origin.reason
            bundleID = origin.iconBundleID
            iconBundleID = origin.iconBundleID
            sfFallback = origin.sfFallback
            groupKey = origin.groupKey
            groupNoun = origin.groupNoun
            sessionID = origin.sessionID
            note = origin.note
        } else {
            var b = Self.bucket(for: a, ownPID: ownPID,
                                resolvedProcName: identity.processNameForBucketing)
            // Demote OS/daemon plumbing — a bare process with no .app bundle
            // (mds_stores, dataaccessd, nsurlsessiond, cloudd…) — from Apps to
            // System, so the Apps bucket (and the menu-bar icon's "an app is
            // keeping you awake" state) stays reserved for real, user-facing
            // applications (Claude, Arc/WebRTC, ChatGPT, Messages…).
            if b == .apps, identity.bundleID == nil { b = .system }
            bucket = b
            title = identity.displayName
            reason = friendlyReason(for: a, appName: identity.displayName)
            bundleID = identity.bundleID
            iconBundleID = identity.iconBundleIDOrPath
            sfFallback = nil
            // Our own hold is two assertions (idle + PreventSystemSleep, see
            // CaffeinationController.activate) — show it as the one hold it is.
            if b == .thisApp && a.rawName.hasPrefix(CaffeinationController.namePrefix) {
                groupKey = "self"
            }
        }

        // Apply any manual override. `natural` is what the automatic sorting
        // chose; `effective` is what we actually display in. The override is
        // matched across ALL of the holder's identity tokens, so a
        // value stored under the bundleID while the PID was live still matches a
        // later row that only resolves to its exec path / proc name once the PID
        // dies — instead of silently reverting to Auto.
        let natural = bucket
        let key = identityKey(bundleID: bundleID, executablePath: executablePath,
                              displayName: title, processName: a.rawName)
        var effective = matchOverride(overrides,
                                      bundleID: bundleID,
                                      executablePath: executablePath,
                                      displayName: title,
                                      processName: a.rawName) ?? natural
        // "This App" is locked (item 1): Awake's OWN hold is always This App and
        // can't be reassigned, and no foreign holder can be moved INTO This App.
        // Enforced here as defense-in-depth even if a stale override slipped
        // through (the Categories picker also won't offer/allow it).
        if natural == .thisApp {
            effective = .thisApp
        } else if effective == .thisApp {
            effective = natural
        }

        let row = AssertionRow(
            id: a.id,
            bucket: effective,
            naturalBucket: natural,
            title: title,
            reason: reason,
            bundleID: bundleID,
            iconBundleID: iconBundleID,
            timeoutSecsLeft: a.timeoutSecsLeft,
            isMuted: effective == .system,
            rawName: a.rawName,
            rawType: a.rawType,
            ownerPID: a.ownerPID,
            isCaffeinate: a.ownerProcName == "caffeinate",
            executablePath: executablePath,
            sfFallback: sfFallback,
            groupKey: groupKey,
            groupNoun: groupNoun,
            sessionID: sessionID,
            note: note
        )
        return Classified(key: key, row: row)
    }

    @MainActor
    static func rows(from assertions: [PowerAssertion],
                     ownPID: Int32,
                     showSystem: Bool,
                     overrides: [String: Bucket] = [:]) -> [Bucket: [AssertionRow]] {

        var buckets: [Bucket: [AssertionRow]] = [:]
        var seenIDs = Set<String>()

        for a in assertions {
            // Fast path: with NO overrides, a non-blocking holder (which would
            // land in System) can be dropped up-front while "Show system" is off.
            // When overrides exist we must do the full pass so an override OUT of
            // System still surfaces such a holder (gated below on EFFECTIVE bucket).
            if skipsUnclassified(a, showSystem: showSystem, overrides: overrides) { continue }

            guard !seenIDs.contains(a.id) else { continue }
            seenIDs.insert(a.id)

            let c = classify(a, ownPID: ownPID, overrides: overrides)
            if shows(c.row, showSystem: showSystem) {
                buckets[c.row.bucket, default: []].append(c.row)
            }
        }
        return finish(buckets)
    }

    /// `rows(...)` plus the seen-holders batch, from ONE classification pass.
    /// refresh() needs both every tick; computing them separately classified
    /// every assertion twice, and classifying a `caffeinate` walks its whole
    /// process ancestry (sysctl + proc_pidpath + bundle reads per ancestor).
    ///
    /// The seen batch covers the FULL classified set, BEFORE any show-system
    /// gate: a holder whose EFFECTIVE bucket is System while "Show System" is
    /// off is dropped from `rows`, so recording seen holders from the rows
    /// would never bump its lastSeen, aging it out of the registry while it's
    /// actively holding and orphaning its override.
    /// (key, displayName, naturalBucket) per unique assertion id.
    @MainActor
    static func rowsAndSeen(from assertions: [PowerAssertion],
                            ownPID: Int32,
                            showSystem: Bool,
                            overrides: [String: Bucket] = [:])
        -> (rows: [Bucket: [AssertionRow]], seen: [SeenBatchItem]) {

        var buckets: [Bucket: [AssertionRow]] = [:]
        var seen: [SeenBatchItem] = []
        // Separate de-dup sets so each output keeps exactly the semantics of
        // its standalone function (rows() de-dups only what passes its fast path).
        var seenIDs = Set<String>()
        var rowIDs = Set<String>()

        for a in assertions {
            let firstForSeen = seenIDs.insert(a.id).inserted
            let wantsRow = !skipsUnclassified(a, showSystem: showSystem, overrides: overrides)
                && !rowIDs.contains(a.id)
            guard firstForSeen || wantsRow else { continue }

            let c = classify(a, ownPID: ownPID, overrides: overrides)
            if firstForSeen { seen.append(seenItem(c)) }
            if wantsRow {
                rowIDs.insert(a.id)
                if shows(c.row, showSystem: showSystem) {
                    buckets[c.row.bucket, default: []].append(c.row)
                }
            }
        }
        return (finish(buckets), seen)
    }

    /// rows()'s fast path: with NO overrides, a non-blocking holder is never
    /// shown while "Show system" is off.
    private static func skipsUnclassified(_ a: PowerAssertion, showSystem: Bool,
                                          overrides: [String: Bucket]) -> Bool {
        overrides.isEmpty && !a.type.blocksSystemSleep && !showSystem
    }

    /// The show-system gate tests the EFFECTIVE bucket: an override INTO
    /// System respects showSystem, and an override OUT OF System reveals a
    /// previously-hidden holder.
    private static func shows(_ row: AssertionRow, showSystem: Bool) -> Bool {
        !(row.bucket == .system && !showSystem)
    }

    private static func seenItem(_ c: Classified) -> SeenBatchItem {
        SeenBatchItem(key: c.key,
                      displayName: c.row.title,
                      naturalBucket: c.row.naturalBucket,
                      bundleID: c.row.bundleID,
                      iconPath: c.row.iconBundleID,
                      tokens: c.row.identityKeys)
    }

    private static func finish(_ input: [Bucket: [AssertionRow]]) -> [Bucket: [AssertionRow]] {
        var buckets = input
        // Collapse each bucket's grouped states into one row apiece, then sort:
        // timed rows first (shortest remaining), then by title.
        for key in buckets.keys {
            buckets[key] = collapseGroups(buckets[key] ?? [])
            buckets[key]?.sort { lhs, rhs in
                switch (lhs.timeoutSecsLeft, rhs.timeoutSecsLeft) {
                case let (l?, r?): return l < r
                case (_?, nil):    return true
                case (nil, _?):    return false
                case (nil, nil):   return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
            }
        }

        return buckets
    }

    // MARK: - Grouping

    /// Collapse rows that represent ONE ongoing state into a single row.
    ///
    /// A working Claude Code session re-spawns its 5-minute keepalive every few
    /// minutes, so two of them overlap most of the time and several sessions
    /// multiply that — as separate rows it reads as a pile of identical holders
    /// instead of "Claude Code is working". Members are merged into their
    /// representative, which shows the count of distinct SESSIONS (not
    /// processes) and the longest remaining time, since the state lasts until
    /// the last member expires.
    ///
    /// Rows with no group key pass through untouched, in their original order.
    private static func collapseGroups(_ rows: [AssertionRow]) -> [AssertionRow] {
        guard rows.contains(where: { $0.groupKey != nil }) else { return rows }

        var out: [AssertionRow] = []
        var slotForGroup: [String: Int] = [:]     // group key → index in `out`
        var members: [String: [AssertionRow]] = [:]

        for row in rows {
            guard let key = row.groupKey else { out.append(row); continue }
            members[key, default: []].append(row)
            if slotForGroup[key] == nil {
                slotForGroup[key] = out.count
                out.append(row)               // placeholder; merged in below
            }
        }
        // Merge every group, including single-member ones, so a group's row id
        // stays "group:<key>" as members come and go rather than flipping to a
        // per-process id whenever a session happens to hold exactly one.
        for (key, list) in members {
            guard let slot = slotForGroup[key], let merged = merge(list) else { continue }
            out[slot] = merged
        }
        return out
    }

    /// One row standing for a whole group. The representative is the first
    /// member that still has a live owner, so a session that's genuinely working
    /// describes the group even when an orphaned, expiring member came first.
    /// Failing that, a display-holding member wins so a group that keeps the
    /// screen on says so rather than the weaker "keeping system awake".
    private static func merge(_ members: [AssertionRow]) -> AssertionRow? {
        guard let first = members.first else { return nil }
        let representative = members.first { $0.sessionID != nil }
            ?? members.first { AssertionType(rawType: $0.rawType).blocksDisplaySleep }
            ?? first
        var row = representative

        // Stable id: the group outlives any individual member, and re-keying it
        // as members expire would churn the list's identity every few minutes.
        row.id = "group:" + (representative.groupKey ?? representative.title)

        // The state ends when the LAST member does; nil (no kernel timeout)
        // means indefinite and wins outright.
        row.timeoutSecsLeft = members.contains { $0.timeoutSecsLeft == nil }
            ? nil
            : members.compactMap(\.timeoutSecsLeft).max()

        // The representative's pid alone would leave the other members out of
        // anything done to the row (Stop Terminal Commands).
        var seenPIDs = Set<Int32>()
        row.memberPIDs = members.map(\.ownerPID).filter { seenPIDs.insert($0).inserted }

        let sessions = Set(members.compactMap(\.sessionID)).count
        row.sessionCount = max(1, sessions)
        if sessions > 1, let noun = representative.groupNoun {
            row.reason = representative.reason.isEmpty
                ? "\(sessions) \(noun)s"
                : representative.reason + " · \(sessions) \(noun)s"
        }
        return row
    }

    // MARK: - Bucketing

    static func bucket(for a: PowerAssertion, ownPID: Int32, resolvedProcName: String) -> Bucket {
        // 1. THIS APP — our own native IOPMAssertion.
        if a.effectivePID == ownPID
            || a.rawName.hasPrefix(CaffeinationController.namePrefix) {
            return .thisApp
        }

        // 2. YOU (manual caffeinate) — a caffeinate process the user launched.
        if a.ownerProcName == "caffeinate"
            || a.rawName == "caffeinate command-line tool"
            || a.rawName.localizedCaseInsensitiveContains("caffeinate") {
            return .you
        }

        // 3. SYSTEM — Apple power/window/HID/sharing daemons & informational types.
        if !a.type.blocksSystemSleep { return .system }
        if systemProcs.contains(a.ownerProcName) || systemProcs.contains(resolvedProcName) {
            return .system
        }
        if a.rawName.localizedCaseInsensitiveContains("display is on") { return .system }

        // 4. APPS — everything else that blocks sleep.
        return .apps
    }

    // MARK: - Friendly reason

    /// A short descriptor of WHY sleep is held, WITHOUT the app name (the row's
    /// title already shows the app/command). e.g. "audio/WebRTC (call)",
    /// "FinishTask", "display is on". Empty for caffeinate (the title is the
    /// command and the countdown carries the time).
    static func friendlyReason(for a: PowerAssertion, appName: String) -> String {
        let haystack = (a.rawName + " " + (a.details ?? "") + " " + (a.localizedReason ?? ""))
            .lowercased()

        // caffeinate CLI (YOU bucket): title is the command, countdown shows time.
        if a.ownerProcName == "caffeinate" || haystack.contains("caffeinate") {
            return ""
        }
        // Claude Desktop holds an Electron power-save blocker for as long as the
        // app is open. It looks like the agent stack's caffeinate states but
        // means something much weaker — the app is running, not that work is in
        // flight — so name that difference instead of falling through to a
        // generic "keeping system awake".
        if appName == "Claude" && haystack.contains("electron") {
            return "app is open"
        }
        // WebRTC / RTC audio (call).
        if haystack.contains("webrtc") || haystack.contains("rtcaudio") {
            return "audio or video call"
        }
        // Core audio / media device, or browser holding the display.
        if haystack.contains("coreaudio") || haystack.contains("audiodevice") || haystack.contains("ioaudio") {
            return "audio or media"
        }
        if a.type == .preventUserIdleDisplaySleep && knownBrowsers.contains(appName) {
            return "audio or media"
        }
        // Now-playing / media playback.
        if haystack.contains("nowplaying") || haystack.contains("avplayer") || haystack.contains("playing") {
            return "media playback"
        }
        // FinishTask.
        if haystack.contains("finishtask") {
            return "finishing a task"
        }
        // Network / download.
        if haystack.contains("cfnetwork") || haystack.contains("download") || a.type == .networkClientActive {
            return "network activity"
        }
        // Push notifications.
        if a.type == .applePushServiceTask || haystack.contains("apsd") {
            return "push notifications"
        }
        // Display is on.
        if haystack.contains("display is on") {
            return "display is on"
        }
        // Background task.
        if a.type == .backgroundTask || haystack.contains("runningboard") {
            return "background task"
        }
        // Fallback by type.
        if a.type.blocksDisplaySleep { return "keeping display awake" }
        if a.type.blocksSystemSleep { return "keeping system awake" }
        return a.rawType
    }

}

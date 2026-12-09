import Foundation
import AppKit
import UserNotifications

/// Central coordinator. Owns caffeination, hotkey, login item, timers, and the
/// bucketed assertion snapshot the views render.
@MainActor
@Observable
final class AwakeModel {

    // MARK: - Observable state

    var isActive: Bool = false { didSet { syncLabel() } }
    /// The preset duration the current hold was started from (15m…8h or
    /// indefinite), so the menu can highlight which duration button is active.
    /// nil for custom / "until time" / extended holds and when idle.
    var activeDuration: TimerDuration?
    var buckets: [Bucket: [AssertionRow]] = [:] { didSet { syncLabel() } }

    // MARK: - Menu-bar label inputs

    /// What the menu-bar label draws, as stored values that change only when
    /// the drawing would. `buckets` is replaced on every refresh (5 s idle,
    /// 1 Hz holding) and its rows' countdowns differ every time, so a label
    /// reading `iconHolders`/`iconState`/`appsSlotIcon` (all derived from
    /// `buckets`) was re-rendered and re-sent to the menu bar (a ControlCenter
    /// scene update) on every refresh even when the glyph was identical.
    private(set) var labelHolders = IconHolders()
    private(set) var labelState: IconState = .idle
    private(set) var labelAppIconSource: AppIconSource?

    struct AppIconSource: Equatable {
        var bundleID: String?
        var path: String?
    }

    /// Recompute the label inputs; assign only on change so Observation
    /// doesn't invalidate the label for nothing.
    private func syncLabel() {
        let holders = iconHolders
        if holders != labelHolders { labelHolders = holders }
        let state = iconState
        if state != labelState { labelState = state }
        let source = leastTransientAppRow.map { AppIconSource(bundleID: $0.bundleID, path: $0.iconBundleID) }
        if source != labelAppIconSource { labelAppIconSource = source }
    }

    /// `appsSlotIcon` for the menu-bar label, from the change-only inputs.
    /// The layout is read FIRST and the guard short-circuits, so with no
    /// app-icon option on, `labelAppIconSource` is never read and Observation
    /// doesn't tie the label to it: a change of the leading app then costs no
    /// redraw. (Keep that order.)
    var labelAppsIcon: NSImage? {
        let layout = prefs.iconLayout
        guard layout.appIconMain || layout.appIconCorner || layout.focus == .otherAppsFirst,
              let source = labelAppIconSource else { return nil }
        return AppIdentityResolver.icon(forBundleID: source.bundleID, path: source.path)
    }

    /// True when the last hotkey registration failed (combo already in use).
    var hotKeyUnavailable: Bool = false
    /// The same for the display shortcut.
    var screenHotKeyUnavailable: Bool = false

    var prefs = AppPreferences()
    var loginItem = LoginItem()

    var iconState: IconState {
        // Reads post-override buckets, so manual category overrides change which
        // axis (S/C/A) a holder contributes to, and the icon reflects them.
        // S = our own native Awake hold. isActive flips synchronously on toggle;
        // ownNativeHoldPresent is the async IOKit read-back of OUR OWN assertion
        // specifically (NOT any foreign holder a user overrode INTO "This App").
        // OR covers both windows.
        let s = isActive || ownNativeHoldPresent
        // C = a caffeinate the user launched manually (CLI) — the "You" bucket.
        let c = !(buckets[.you]?.isEmpty ?? true)
        // A = a real, user-facing app holding sleep — the "Apps" bucket.
        let a = !(buckets[.apps]?.isEmpty ?? true)

        switch (s, c, a) {
        case (false, false, false): return .idle
        case (true,  _,     false): return .selfOnly      // S precedence over C
        case (false, true,  false): return .cliOnly
        case (false, false, true):  return .appOnly
        case (true,  _,     true):  return .selfAndApp    // S precedence over C
        case (false, true,  true):  return .cliAndApp
        }
    }

    /// The independent active-holder booleans feeding the menu-bar renderer — the
    /// layout (not a baked-in precedence) decides what's shown. Unlike `iconState`
    /// this does NOT collapse self over cli, so a custom priority can pick either.
    var iconHolders: IconHolders {
        IconHolders(
            thisApp: isActive || ownNativeHoldPresent,
            you: !(buckets[.you]?.isEmpty ?? true),
            apps: !(buckets[.apps]?.isEmpty ?? true)
        )
    }

    /// The least-transient (most persistent) app currently holding sleep — the
    /// one whose real icon represents the Apps slot when "Show the app's icon"
    /// is on. An indefinite hold (no kernel timeout) beats any timed one; among
    /// timed holds the longest remaining wins; ties break on the stable
    /// identityKey so the choice doesn't flicker between 1 Hz refreshes.
    /// (Computed fresh — NOT buckets[.apps].first, which is sorted shortest-
    /// remaining-first, i.e. the MOST transient row.)
    var leastTransientAppRow: AssertionRow? {
        (buckets[.apps] ?? []).min { l, r in
            switch (l.timeoutSecsLeft, r.timeoutSecsLeft) {
            case (nil, nil):          return l.identityKey < r.identityKey
            case (nil, _?):           return true     // indefinite precedes timed
            case (_?, nil):           return false
            case let (a?, b?):
                if a != b { return a > b }            // longer remaining precedes
                return l.identityKey < r.identityKey
            }
        }
    }

    /// The resolved icon for the Apps slot when "Show the app's icon" is on,
    /// else nil (→ the renderer draws the colored dot). The guard makes this
    /// cost nothing when the option is off; icon resolution is FIFO-cached in
    /// AppIdentityResolver, so steady state is a dictionary hit (no NSWorkspace
    /// call per render). nil when no app holds or no icon resolves → dot.
    var appsSlotIcon: NSImage? {
        let layout = prefs.iconLayout
        // Resolve when either app-icon option is on, OR when "Show other apps in
        // front" is selected (that mode mandates the real icon as the main mark).
        guard layout.appIconMain || layout.appIconCorner || layout.focus == .otherAppsFirst,
              let row = leastTransientAppRow else { return nil }
        return AppIdentityResolver.icon(forBundleID: row.bundleID, path: row.iconBundleID)
    }

    /// True when OUR OWN native IOPMAssertion is present in the latest read-back.
    /// Tests our assertion specifically — a row whose rawName carries our
    /// namePrefix AND whose NATURAL bucket is "This App" — rather than trusting
    /// the post-override buckets[.thisApp], which a user can pollute by overriding
    /// any foreign holder INTO "This App". Scans all buckets, since an override
    /// could also have moved our own row OUT of "This App".
    var ownNativeHoldPresent: Bool {
        for rows in buckets.values {
            for row in rows where row.naturalBucket == .thisApp
                && row.rawName.hasPrefix(CaffeinationController.namePrefix) {
                return true
            }
        }
        return false
    }

    // MARK: - Collaborators

    private let controller = CaffeinationController()
    private let lidOverride = LidCloseOverride()
    private var hotKey: GlobalHotKey?
    private var screenHotKey: GlobalHotKey?
    /// The combos those two are registered with right now (nil: none).
    private var hotKeyCombo: KeyComboStore?
    private var screenHotKeyCombo: KeyComboStore?
    private var changeWatcher: AssertionChangeWatcher?
    private let ownPID = getpid()
    private var hasLaunched = false

    /// Absolute wall-clock deadline for a timed hold (nil = indefinite / idle).
    /// The single source of the time left: the menu's countdown draws from it
    /// (a TimelineView, only while visible) and actions read `liveRemaining`,
    /// so nothing ticks to keep a copy current.
    private var deadline: Date?

    /// Wall-clock instant the current timed hold ends (nil = indefinite / idle).
    /// The menu's countdown and "Until 3:45 PM" both draw from it.
    var endDate: Date? { deadline }

    /// Time left on a timed hold, read from the clock (nil = indefinite / idle).
    var liveRemaining: TimeInterval? {
        deadline.map { max(0, $0.timeIntervalSinceNow) }
    }

    /// "+N min" on a running timed hold: re-create it with the time left now
    /// plus `seconds`. No-op when idle or indefinite.
    func extendHold(by seconds: Int) {
        guard isActive, let rem = liveRemaining else { return }
        activateCustom(seconds: Int(rem) + seconds)
    }

    /// When the current stretch of holding began. Kept across extensions and
    /// re-creations so listeners see one continuous hold (nil = idle).
    private var holdStart: Date?

    /// lidOK as last broadcast, so a mid-hold lid-override change posts once.
    private var broadcastLidOK = false

    /// The Mac slept with the lid closed despite the override (see
    /// LidCloseOverride: powerd turned it off with the lid already shut).
    /// Shown in the menu and broadcast until the next hold or a dismiss.
    private(set) var lidSleptAt: Date?

    func dismissLidSleep() {
        guard lidSleptAt != nil else { return }
        lidSleptAt = nil
        broadcast(.snapshot)
    }

    /// Answers `com.mackhaymond.Awake.query` with a snapshot.
    private var queryListener: StateBroadcast.Listener?

    // MARK: - Lifecycle

    func onLaunch() {
        guard !hasLaunched else { return }
        hasLaunched = true

        LidCloseOverride.resetIfLeftEngaged()
        lidOverride.onLidSleep = { [weak self] sleptAt in
            guard let self else { return }
            lidSleptAt = sleptAt
            broadcast(.snapshot)
        }
        // A display-shortcut hold the last run never got to end (crash, SIGKILL).
        if let before = UserDefaults.standard.object(forKey: Self.screenHoldRestoreKey) as? Bool {
            prefs.ourHoldBlocksDisplay = before
            UserDefaults.standard.removeObject(forKey: Self.screenHoldRestoreKey)
        }
        controller.blocksDisplay = prefs.ourHoldBlocksDisplay
        installHotKey(from: prefs.hotKey)
        installScreenHotKey(from: prefs.screenHotKey)
        loginItem.refresh()
        queryListener = StateBroadcast.Listener(name: StateBroadcast.queryName) { [weak self] _ in
            self?.broadcast(.snapshot, withHolders: true)
        }
        commandListener = StateBroadcast.Listener(name: StateBroadcast.commandName) { [weak self] info in
            self?.receiveCommand(info)
        }
        // powerd tells us when the holder list changes; the timers below only
        // back that up (see scheduleTimers).
        changeWatcher = AssertionChangeWatcher { [weak self] in self?.refresh() }
        if changeWatcher == nil {
            StateBroadcast.log.error("assertion change notifications unavailable; polling every \(Self.pollInterval, privacy: .public) s")
        }
        refresh()
        scheduleTimers()

        // Opt-in: start a hold immediately on launch (pairs with Launch at Login).
        if prefs.activateOnLaunch && !isActive {
            activate(duration: prefs.defaultDuration)
        }
    }

    func onQuit() {
        let wasActive = isActive
        controller.invalidate()
        lidOverride.disengage()
        restoreDisplayPrefAfterScreenHold()
        // A `quit` command gets its `off` reply even from idle.
        if wasActive || commandID != nil {
            isActive = false
            deadline = nil
            broadcast(.off)
        }
        queryListener = nil
        commandListener = nil
        hotKey?.invalidate()
        hotKey = nil
        screenHotKey?.invalidate()
        screenHotKey = nil
        changeWatcher?.stop()
        changeWatcher = nil
        stopTimers()
    }

    // MARK: - Caffeination

    func toggle() {
        if isActive {
            deactivate()
        } else {
            activate(duration: prefs.defaultDuration)
        }
    }

    /// "Keep the display awake" as it was before the display shortcut started the
    /// running hold, to put back when that hold ends. nil when the running
    /// hold wasn't started that way, or the setting was changed since (an
    /// explicit choice stands).
    /// Kept on disk too, so a crash or SIGKILL mid-hold doesn't leave the
    /// setting stuck on: the next launch puts it back.
    private var displayPrefBeforeScreenHold: Bool? {
        didSet {
            if let v = displayPrefBeforeScreenHold {
                UserDefaults.standard.set(v, forKey: Self.screenHoldRestoreKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.screenHoldRestoreKey)
            }
        }
    }
    private static let screenHoldRestoreKey = "awake.displayPrefBeforeScreenHold"

    /// The display shortcut: the screen part, on or off on its own.
    /// - Holding: flips "Keep the display awake" on the live hold (and keeps
    ///   it, as the menu's switch does). A hold this shortcut started ends.
    /// - Idle: starts the default hold with the screen on; the setting goes
    ///   back to what it was when that hold ends.
    func toggleScreen() {
        if isActive {
            if displayPrefBeforeScreenHold != nil {
                deactivate()   // endHold puts the setting back
            } else {
                setDisplayHold(!prefs.ourHoldBlocksDisplay)
            }
            return
        }
        let before = prefs.ourHoldBlocksDisplay
        prefs.ourHoldBlocksDisplay = true
        activate(duration: prefs.defaultDuration)
        if isActive {
            displayPrefBeforeScreenHold = before
        } else {
            prefs.ourHoldBlocksDisplay = before
        }
    }

    /// Put "Keep the display awake" back after a display-shortcut hold.
    private func restoreDisplayPrefAfterScreenHold() {
        guard let before = displayPrefBeforeScreenHold else { return }
        displayPrefBeforeScreenHold = nil
        prefs.ourHoldBlocksDisplay = before
        controller.blocksDisplay = before
    }

    /// `event` overrides what's broadcast; by default `on` from idle and
    /// `extended` when replacing a running hold.
    func activate(duration: TimerDuration, event: StateBroadcast.Event? = nil) {
        let wasActive = isActive
        controller.blocksDisplay = prefs.ourHoldBlocksDisplay
        let seconds = duration.seconds
        let reason = duration == .indefinite ? "Manual hold" : "Timed hold (\(duration.label))"
        let ok = controller.activate(reason: reason, seconds: seconds)
        // controller.activate() released the old hold before failing.
        guard ok else { if wasActive { endHold(.off) }; return }

        isActive = true
        activeDuration = duration
        deadline = seconds.map { Date().addingTimeInterval(TimeInterval($0)) }
        holdStarted(wasActive: wasActive, event: event)
    }

    /// Activate with an arbitrary number of seconds (custom timer from the UI).
    /// `preset` keeps a preset's highlight across a re-create (display toggle).
    func activateCustom(seconds: Int, event: StateBroadcast.Event? = nil, preset: TimerDuration? = nil) {
        let wasActive = isActive
        controller.blocksDisplay = prefs.ourHoldBlocksDisplay
        guard seconds > 0 else { activate(duration: .indefinite, event: event); return }
        let label = seconds < 60 ? "\(seconds) sec" : "\(seconds / 60) min"
        let ok = controller.activate(reason: "Timed hold (\(label))", seconds: seconds)
        guard ok else { if wasActive { endHold(.off) }; return }
        isActive = true
        activeDuration = preset   // nil for custom / "until time" / extended
        deadline = Date().addingTimeInterval(TimeInterval(seconds))
        holdStarted(wasActive: wasActive, event: event)
    }

    /// Shared tail of activate()/activateCustom(), once the assertions exist.
    private func holdStarted(wasActive: Bool, event: StateBroadcast.Event?) {
        if !wasActive {
            holdStart = Date()
            lidSleptAt = nil
        }
        syncLidOverride(recheckPower: true, announce: false)
        broadcast(event ?? (wasActive ? .extended : .on))
        refresh()
        scheduleTimers()   // new deadline, lid upkeep
    }

    func deactivate() {
        StateBroadcast.log.notice("hold stopped")
        endHold(.off)
    }

    /// Release the hold and tell listeners why: `off` (stopped) or `ended`
    /// (a timed hold ran out).
    private func endHold(_ event: StateBroadcast.Event) {
        controller.release()
        lidOverride.disengage()
        restoreDisplayPrefAfterScreenHold()
        isActive = false
        activeDuration = nil
        deadline = nil
        broadcast(event)
        holdStart = nil
        refresh()
        scheduleTimers()   // no deadline or lid upkeep any more
    }

    /// Post the current state. Off/ended still carry the finished stretch's start.
    /// While a command runs, posts carry its id; `set` mutes them and replies once.
    private func broadcast(_ event: StateBroadcast.Event, withHolders: Bool = false) {
        guard !broadcastMuted else { return }
        let lidOK = isActive && lidOverride.isEngaged
        let power = PowerStatus.current()
        var holders: [StateBroadcast.Holder]?
        if withHolders || watchUntil != nil {
            // Aged to now: the rows may come from a refresh up to a minute old.
            holders = StateBroadcast.Holder.from(buckets, elapsed: -bucketsReadAt.timeIntervalSinceNow)
        }
        let state = StateBroadcast.State(
            active: isActive,
            start: holdStart,
            end: isActive ? deadline : nil,
            displayOn: isActive && prefs.ourHoldBlocksDisplay,
            lidOK: lidOK,
            preset: isActive ? activeDuration?.rawValue : nil,
            lidPaused: isActive && prefs.lidClosedStaysAwake && !lidOK,
            prefDisplayAwake: prefs.ourHoldBlocksDisplay,
            prefLidClosed: prefs.lidClosedStaysAwake,
            prefLidBatteryFloor: prefs.lidClosedBatteryFloor,
            iconHidden: !prefs.showInMenuBar,
            defaultDuration: prefs.defaultDuration.rawValue,
            hotkey: prefs.hotKey.displayString,
            onAC: power.onAC,
            battery: power.batteryPercent,
            holders: holders,
            youCount: holders == nil ? nil : ownCaffeinatePIDs.count,
            lidSleptAt: lidSleptAt
        )
        broadcastLidOK = lidOK
        if let holders {
            sentHolderIdentity = StateBroadcast.Holder.signature(holders)
            sentHoldersAt = Date()
        }
        StateBroadcast.post(event, state, requestID: commandID)
        commandReplied = commandID != nil
    }

    // MARK: - Holder watch

    /// While set and in the future, pushes carry `holders` and a change to the
    /// holder list posts a snapshot (at most 1/s). A listener renews it; it
    /// lapses on its own so a crashed listener can't keep us at 1 Hz.
    private var watchUntil: Date?
    private static let watchLease: TimeInterval = 60
    private var sentHolderIdentity: [[String]]?
    private var sentHoldersAt: Date?

    private func setWatch(_ on: Bool) {
        let wasWatching = watchUntil != nil
        watchUntil = on ? Date().addingTimeInterval(Self.watchLease) : nil
        if !on { sentHolderIdentity = nil }
        if wasWatching != on {
            scheduleTimers()
            if on { refresh() }
        }
    }

    /// After each refresh: lapse an unrenewed watch, else post if the list changed.
    private func announceHolderChanges() {
        guard let until = watchUntil else { return }
        guard until > Date() else { setWatch(false); return }
        let identity = StateBroadcast.Holder.signature(StateBroadcast.Holder.from(buckets))
        guard identity != sentHolderIdentity else { return }
        // Throttled: a skipped change is still pending and the next 1 Hz refresh posts it.
        if let sent = sentHoldersAt, -sent.timeIntervalSinceNow < 1 { return }
        broadcast(.snapshot)
    }

    /// Set the "keep display awake" preference and apply it to any live hold in
    /// ONE place, so the menu toggle and the Settings toggle share a single side
    /// effect (no double re-creation of the assertion when both are on screen).
    /// Idle, there's no re-create to announce it, so post a snapshot directly.
    func setDisplayHold(_ value: Bool) {
        // Chosen outright (menu, Settings, the notch, the display shortcut on a hold
        // it didn't start): it stands after this hold too.
        displayPrefBeforeScreenHold = nil
        guard prefs.ourHoldBlocksDisplay != value else { return }
        prefs.ourHoldBlocksDisplay = value
        if isActive {
            applyDisplayHoldPreference()
        } else {
            broadcast(.snapshot)
        }
    }

    /// "Keep running with the lid closed", applied to a live hold right away.
    func setLidClosed(_ value: Bool) {
        guard prefs.lidClosedStaysAwake != value else { return }
        prefs.lidClosedStaysAwake = value
        syncLidOverride(announce: false)
        scheduleTimers()   // lid upkeep follows the preference
        broadcast(.snapshot)
    }

    /// Settings changed a value the payload carries but no setter above owns
    /// (battery floor, default duration, hotkey): apply and announce it.
    func announcePrefs() {
        if isActive { syncLidOverride(recheckPower: true, announce: false) }
        broadcast(.snapshot)
    }

    /// "Show in menu bar". Also the MenuBarExtra's isInserted setter, so a
    /// ⌘-drag out of the menu bar lands here too.
    func setShowInMenuBar(_ value: Bool) {
        guard prefs.showInMenuBar != value else { return }
        prefs.showInMenuBar = value
        broadcast(.snapshot)
    }

    // MARK: - Commands

    /// The id of the command being handled; state posts meanwhile carry it.
    private var commandID: String?
    /// Whether a post has answered the current command yet.
    private var commandReplied = false
    /// Holds back posts while `set` applies several settings, so it replies once.
    private var broadcastMuted = false

    private var commandListener: StateBroadcast.Listener?

    private func receiveCommand(_ info: [AnyHashable: Any]?) {
        switch StateBroadcast.Command.parse(info) {
        case .success(let command):
            StateBroadcast.log.notice("command \(command.action.name, privacy: .public) id=\(command.id, privacy: .public)")
            handle(command)
        case .failure(let rejection):
            StateBroadcast.log.error("ignored command id=\(rejection.id ?? "-", privacy: .public): \(rejection.reason, privacy: .public)")
        }
    }

    /// Run a command the way the matching menu/Settings control would, then
    /// make sure exactly one state post carries its id (a no-op answers with
    /// a snapshot).
    func handle(_ command: StateBroadcast.Command) {
        commandID = command.id
        commandReplied = false
        defer {
            commandID = nil
            commandReplied = false
            broadcastMuted = false
        }

        switch command.action {
        case .start(.indefinite):
            activate(duration: .indefinite)
        case .start(.defaultDuration):
            activate(duration: prefs.defaultDuration)
        case .start(.seconds(let seconds)):
            if let preset = TimerDuration(rawValue: seconds), preset != .indefinite {
                activate(duration: preset)
            } else {
                activateCustom(seconds: seconds)
            }
        case .start(.until(let date)):
            // Round up so the hold never ends before `until` (parse ensured ≥ 1 s).
            activateCustom(seconds: max(1, Int(date.timeIntervalSinceNow.rounded(.up))))
        case .extend(let seconds):
            // Same as "+15 min": only a running timed hold has an end to move.
            extendHold(by: seconds)
        case .stop:
            if isActive { deactivate() }
        case .set(let settings):
            let wasActive = isActive
            broadcastMuted = true
            if let hidden = settings.iconHidden { setShowInMenuBar(!hidden) }
            if let lid = settings.lidClosed { setLidClosed(lid) }
            if let display = settings.displayAwake { setDisplayHold(display) }
            broadcastMuted = false
            // A failed display re-create ends the hold; say so as `off`.
            broadcast(wasActive && !isActive ? .off : .snapshot)
        case .openSettings:
            // Opening takes most of a second; reply first so the caller's
            // spinner doesn't wait on the window.
            DispatchQueue.main.async { SettingsWindow.open() }
        case .watch(let on):
            setWatch(on)
        case .stopCommands:
            // The holder list catches up on the next refresh (a watched push).
            killStrayCaffeinate()
        case .quit:
            // onQuit posts `off` with this id; terminate doesn't return.
            NSApp.terminate(nil)
        }
        if !commandReplied { broadcast(.snapshot) }
    }

    /// Re-create the live assertion with the current `blocksDisplay` preference.
    /// The display-vs-system assertion TYPE is only chosen at activate() time, so
    /// flipping "Keep the Display Awake" while a hold is active would otherwise
    /// leave the kernel assertion unchanged. Preserves the remaining time
    /// (indefinite stays indefinite; a timed hold keeps its countdown) by
    /// releasing and re-creating with the new type. No-op when idle.
    func applyDisplayHoldPreference() {
        guard isActive else { return }
        controller.blocksDisplay = prefs.ourHoldBlocksDisplay
        if let rem = liveRemaining {
            let seconds = max(1, Int(rem.rounded()))
            // The chosen preset is unchanged here — only the assertion TYPE
            // (display vs system) is swapped — so carry the duration-button
            // highlight (and the broadcast `preset`) across the re-create.
            activateCustom(seconds: seconds, event: .snapshot, preset: activeDuration)
        } else {
            activate(duration: .indefinite, event: .snapshot)
        }
    }

    // MARK: - Hotkey

    func installHotKey(from combo: KeyComboStore) {
        // Already the live shortcut (Reset to Defaults, or the same combo
        // recorded again): Carbon refuses a second registration of a combo
        // this process holds, which used to flag a working shortcut as
        // "unavailable".
        if combo == hotKeyCombo { hotKeyUnavailable = false; return }
        // Register the NEW combo FIRST. Only tear down the old hotkey and swap if
        // the new registration succeeds, so a failed registration (combo already
        // claimed) leaves the previously-working shortcut intact instead of
        // disabling the hotkey entirely.
        // One combo can't do both jobs.
        let candidate = combo == prefs.screenHotKey ? nil : GlobalHotKey(
            keyCode: combo.keyCode,
            carbonModifiers: combo.carbonModifiers
        ) { [weak self] in
            self?.toggle()
        }
        if let candidate {
            hotKey?.invalidate()
            hotKey = candidate
            hotKeyCombo = combo
            hotKeyUnavailable = false
        } else {
            hotKeyUnavailable = true
            // Keep showing (and saving, and broadcasting) the shortcut that
            // still works, not the refused one, which would do nothing while
            // the working one was shown nowhere.
            if let live = hotKeyCombo, prefs.hotKey != live { prefs.hotKey = live }
        }
    }

    /// The display shortcut, installed the same way (new combo first).
    func installScreenHotKey(from combo: KeyComboStore) {
        if combo == screenHotKeyCombo { screenHotKeyUnavailable = false; return }
        let candidate = combo == prefs.hotKey ? nil : GlobalHotKey(
            keyCode: combo.keyCode,
            carbonModifiers: combo.carbonModifiers
        ) { [weak self] in
            self?.toggleScreen()
        }
        if let candidate {
            screenHotKey?.invalidate()
            screenHotKey = candidate
            screenHotKeyCombo = combo
            screenHotKeyUnavailable = false
        } else {
            screenHotKeyUnavailable = true
            if let live = screenHotKeyCombo, prefs.screenHotKey != live {
                prefs.screenHotKey = live
            }
        }
    }

    /// Settings' Reset to Defaults. Both keys are freed first: after the two
    /// shortcuts were swapped, each default is held by the OTHER key, so
    /// registering them one at a time would fail both.
    func resetHotKeys() {
        hotKey?.invalidate(); hotKey = nil; hotKeyCombo = nil
        screenHotKey?.invalidate(); screenHotKey = nil; screenHotKeyCombo = nil
        prefs.hotKey = .default
        prefs.screenHotKey = .screenDefault
        installHotKey(from: .default)
        installScreenHotKey(from: .screenDefault)
    }

    // MARK: - Reading

    /// True while an off-main read is in flight, so overlapping refresh() calls
    /// (e.g. activate() immediately followed by the next timer tick) coalesce
    /// instead of spawning redundant subprocess reads.
    private var isRefreshing = false
    /// A refresh was asked for while one was in flight: that one's read may
    /// predate the change that prompted it (an assertion-change event), so run
    /// one more when it lands.
    private var refreshPending = false
    /// When the rows in `buckets` were read: their `timeoutSecsLeft` are as of
    /// then, and the last read can be up to the backstop interval old.
    @ObservationIgnored private var bucketsReadAt = Date()

    /// Refresh the bucket snapshot. The blocking I/O — the IOKit/pmset assertion
    /// READ (which may spawn pmset) and the per-PID caffeinate argv reads — runs
    /// OFF the main actor in a detached Task so the run loop (menu/label) never
    /// stalls. Classification, cache seeding, persistence, and reconcile then run
    /// back on the MainActor, so Observation and the identity caches stay free of
    /// data races.
    func refresh() {
        guard !isRefreshing else { refreshPending = true; return }
        isRefreshing = true

        let source: AssertionSource = prefs.usePMSetFallback ? .pmset : .ioKit
        // Snapshot the PIDs already resolved so the off-main pre-warm only
        // reads argv for genuinely new caffeinate PIDs.
        let alreadyCached = AppIdentityResolver.cachedCaffeinatePIDs()

        Task.detached { [weak self] in
            // --- Off the main actor: blocking subprocess + IOKit work. ---
            let assertions = AssertionReader.read(preferring: source)
            let readAt = Date()   // rows' timeoutSecsLeft are as of now
            let caffeinatePIDs = assertions
                .filter { $0.ownerProcName == "caffeinate" }
                .map { $0.ownerPID }
            let newPIDs = caffeinatePIDs.filter { !alreadyCached.contains($0) }
            let resolvedCommands = AppIdentityResolver.resolveCaffeinateCommands(for: newPIDs)

            // --- Back on the MainActor: classify, persist, assign, reconcile. ---
            await self?.applyRefresh(assertions: assertions,
                                     resolvedCommands: resolvedCommands,
                                     readAt: readAt)
        }
    }

    /// MainActor tail of refresh(): seed caches, classify, persist, assign, and
    /// reconcile from the off-main read result.
    private func applyRefresh(assertions: [PowerAssertion],
                              resolvedCommands: [Int32: String],
                              readAt: Date) {
        defer {
            isRefreshing = false
            if refreshPending {
                refreshPending = false
                refresh()
            }
        }

        // Invalidate stale caffeinate-command cache entries (PIDs get reused),
        // then seed the freshly-resolved command lines so classification's
        // synchronous lookups hit the cache.
        AppIdentityResolver.pruneCaffeinateCache(
            livePIDs: Set(assertions.map(\.ownerPID))
        )
        AppIdentityResolver.seedCaffeinateCommands(resolvedCommands)

        // One classification pass yields both the displayed buckets and the
        // seen-holders batch.
        let (newBuckets, seenBatch) = AssertionClassifier.rowsAndSeen(
            from: assertions,
            ownPID: ownPID,
            showSystem: prefs.showSystemAssertions,
            overrides: prefs.categoryOverrides
        )

        // Remember every holder we saw (by its NATURAL bucket) so it can be
        // overridden later even when it's no longer active. Built from the FULL
        // classified set (BEFORE the show-system gate), so a holder whose
        // effective bucket is System while "Show System" is off still has its
        // lastSeen bumped and isn't aged out of the registry while active.
        // Batched into a single persist instead of one UserDefaults write per tick.
        prefs.recordSeen(batch: seenBatch)

        buckets = newBuckets
        bucketsReadAt = readAt

        // Reconcile our own hold against IOKit truth: timed holds auto-release in
        // the kernel, which can leave isActive/deadline stale.
        reconcileSelfHold()
        announceHolderChanges()
    }

    /// Number of consecutive refreshes where we believed we held sleep but the
    /// IOKit read-back showed no "This App" assertion. Requires two in a row to
    /// avoid the brief async window right after activation.
    private var missingSelfHoldStreak = 0

    /// If we believe we hold sleep but IOKit consistently shows no assertion of
    /// OURS, the kernel auto-released a timed hold — mirror that in our state.
    ///
    /// Truth is `ownNativeHoldPresent` — our OWN assertion (namePrefix +
    /// naturalBucket==.thisApp), never a foreign holder a user overrode INTO
    /// "This App". We only ever auto-release a TIMED hold, because that
    /// is the only kind the kernel auto-releases; an indefinite hold is never
    /// inferred-released from an empty read-back — a transient pmset/IOKit
    /// miss must not tear down a live forever-hold. We also require the read-back
    /// to be non-empty before counting a miss, so a wholesale empty snapshot
    /// (subprocess/parse hiccup) doesn't masquerade as "our hold vanished".
    private func reconcileSelfHold() {
        guard isActive, deadline != nil else { missingSelfHoldStreak = 0; return }
        if ownNativeHoldPresent {
            missingSelfHoldStreak = 0
            return
        }
        // Don't count a miss against a completely empty read-back (a failed/empty
        // snapshot), only against one that returned holders yet not ours.
        let readBackHadHolders = buckets.values.contains { !$0.isEmpty }
        guard readBackHadHolders else { return }
        missingSelfHoldStreak += 1
        if missingSelfHoldStreak == 1 {
            // Refreshes are event-driven now, so the confirming second read
            // might otherwise wait for the backstop: ask for it in a second.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.missingSelfHoldStreak > 0 else { return }
                    self.refresh()
                }
            }
        }
        if missingSelfHoldStreak >= 2 {
            missingSelfHoldStreak = 0
            StateBroadcast.log.notice("hold ended: our assertion is missing from the read-back")
            endHold(.ended)   // controller.release() tolerates an already-gone id
        }
    }

    // MARK: - Timer

    // What runs when:
    // - Menu open, or a listener watching the holder list: a 1 Hz tick that
    //   refreshes the rows (their kernel-timeout countdowns are read values)
    //   and does the lid upkeep. The hold's own countdown needs no tick: the
    //   menu draws it from `endDate` in a TimelineView.
    // - Otherwise the holder list follows powerd's change notifications
    //   (AssertionChangeWatcher) and a slow backstop refresh catches anything
    //   missed. Nothing shows a countdown with the menu closed — the menu-bar
    //   icon doesn't, the broadcast carries the absolute `end`, and holder
    //   secsLeft is aged to the reply time (`bucketsReadAt`).
    // - A timed hold ends on a one-shot wall-clock timer at its deadline, so
    //   `ended`, the lid hand-back and the broadcast still go out on time
    //   (wall clock: a Mac asleep past the deadline ends it on wake).
    // - While holding with "lid closed" on, the lid override's upkeep (re-assert
    //   over powerd, dead-watchdog check, battery floor) every
    //   `LidCloseOverride` re-assert interval (5 s) instead of every second.

    /// Fixed refresh cadence when powerd's change notifications are unavailable
    /// (the old idle poll).
    private static let pollInterval: TimeInterval = 5
    /// Backstop refresh while change notifications drive the list.
    private static let backstopInterval: TimeInterval = 60
    /// Lid upkeep cadence: LidCloseOverride's re-assert interval.
    private static let lidUpkeepInterval: TimeInterval = 5

    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var backstopTimer: Timer?
    @ObservationIgnored private var lidTimer: Timer?
    @ObservationIgnored private var deadlineTimer: DispatchSourceTimer?
    @ObservationIgnored private var deadlineTimerFor: Date?

    /// Whether the menu's window is on screen (MenuContentView reports it).
    /// Only the freshness of the holder rows' countdowns depends on it: a
    /// missed open leaves them at the last refresh, never the hold's own
    /// countdown or its end.
    @ObservationIgnored private var menuOpen = false
    /// Re-checks the menu window from the tick, so a missed close can't leave
    /// the 1 Hz tick running.
    @ObservationIgnored private var menuVisibleProbe: (() -> Bool)?

    func setMenuOpen(_ open: Bool, probe: (() -> Bool)? = nil) {
        if let probe { menuVisibleProbe = probe }
        guard open != menuOpen else { return }
        menuOpen = open
        if open { refresh() }   // rows current the moment they show
        scheduleTimers()
    }

    /// Bring the timers in line with the current state. Idempotent.
    private func scheduleTimers() {
        let fast = menuOpen || watchUntil != nil
        if fast {
            if tickTimer == nil {
                tickTimer = Self.repeating(1, tolerance: 0.1) { [weak self] in self?.tick() }
            }
            backstopTimer?.invalidate(); backstopTimer = nil
            lidTimer?.invalidate(); lidTimer = nil
        } else {
            tickTimer?.invalidate(); tickTimer = nil
            if backstopTimer == nil {
                let interval = changeWatcher == nil ? Self.pollInterval : Self.backstopInterval
                backstopTimer = Self.repeating(interval, tolerance: interval / 10) { [weak self] in
                    self?.backstop()
                }
            }
            if isActive && prefs.lidClosedStaysAwake {
                if lidTimer == nil { armLidTimer() }
            } else {
                lidTimer?.invalidate(); lidTimer = nil
            }
        }
        scheduleDeadlineTimer()
    }

    private func stopTimers() {
        for t in [tickTimer, backstopTimer, lidTimer] { t?.invalidate() }
        tickTimer = nil; backstopTimer = nil; lidTimer = nil
        deadlineTimer?.cancel(); deadlineTimer = nil; deadlineTimerFor = nil
    }

    private static func repeating(_ interval: TimeInterval, tolerance: TimeInterval,
                                  _ body: @escaping @MainActor () -> Void) -> Timer {
        let t = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { body() }
        }
        t.tolerance = tolerance
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    /// One-shot, re-armed after each fire, so consecutive upkeeps are always a
    /// full interval apart (a repeating timer's late fire would make the next
    /// gap short, the re-assert check skip it, and the real gap double).
    private func armLidTimer() {
        let t = Timer(timeInterval: Self.lidUpkeepInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lidTimer = nil
                if self.isActive { self.syncLidOverride() }
                self.scheduleTimers()
            }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        lidTimer = t
    }

    /// A wall-clock one-shot at the hold's deadline (re-armed only when it moves).
    private func scheduleDeadlineTimer() {
        let target = isActive ? deadline : nil
        guard target != deadlineTimerFor else { return }
        deadlineTimer?.cancel()
        deadlineTimer = nil
        deadlineTimerFor = target
        guard let target else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        let secs = target.timeIntervalSince1970
        let ts = timespec(tv_sec: Int(secs.rounded(.down)),
                          tv_nsec: Int((secs - secs.rounded(.down)) * 1_000_000_000))
        source.schedule(wallDeadline: DispatchWallTime(timespec: ts), leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.deadlineTimer?.cancel()
                self.deadlineTimer = nil
                self.deadlineTimerFor = nil
                self.checkDeadline()
                // A wall-clock fire can land a hair early: re-arm if still holding.
                self.scheduleTimers()
            }
        }
        source.resume()
        deadlineTimer = source
    }

    private func tick() {
        // Self-heal a close the menu's reporter missed.
        if menuOpen, let probe = menuVisibleProbe, !probe() {
            setMenuOpen(false)
            return
        }
        refresh()
        checkDeadline()
        if isActive { syncLidOverride() }
    }

    private func backstop() {
        refresh()
        checkDeadline()
    }

    /// End the hold once its wall-clock deadline has passed.
    private func checkDeadline() {
        guard isActive, let deadline, deadline.timeIntervalSinceNow <= 0 else { return }
        // Kernel will also auto-release; mirror that in UI.
        endHold(.ended)
        if prefs.notifyOnExpiry { Self.notifyExpiry() }
    }

    // MARK: - Lid closed

    /// Latest power reading and when it was taken; re-read at most every 30 s
    /// while a hold is live (the battery floor needn't be checked every upkeep).
    private var power: PowerStatus?
    private var powerCheckedAt: Date?

    /// Engage the clamshell override while a hold is live, the preference is on,
    /// and the Mac is on AC or above the battery floor; otherwise give the lid
    /// back to the system. Runs on every lid upkeep (5 s; every tick while the
    /// menu is open) and directly on a preference change, so a draining battery
    /// hands the lid back by itself. A change
    /// mid-hold is broadcast as a snapshot unless the caller (`announce: false`)
    /// is about to post its own event.
    func syncLidOverride(recheckPower: Bool = false, announce: Bool = true) {
        defer {
            if announce, isActive, lidOverride.isEngaged != broadcastLidOK {
                broadcast(.snapshot)
            }
        }
        guard isActive, prefs.lidClosedStaysAwake else {
            lidOverride.disengage()
            return
        }
        if recheckPower || power == nil || (powerCheckedAt.map { -$0.timeIntervalSinceNow >= 30 } ?? true) {
            power = PowerStatus.current()
            powerCheckedAt = Date()
        }
        let status = power ?? PowerStatus(onAC: true, batteryPercent: nil)
        let aboveFloor = status.onAC || (status.batteryPercent ?? 100) > prefs.lidClosedBatteryFloor
        if aboveFloor {
            lidOverride.engage()
        } else {
            lidOverride.disengage()
        }
    }

    // MARK: - Notifications (opt-in, lazy auth)

    /// Post a local notification that the timed session ended. Authorization is
    /// requested lazily here (never at launch).
    private static func notifyExpiry() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Awake session ended"
            content.body = "Your timed session ended. Your Mac can sleep again."
            let req = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }

    // MARK: - Actions

    /// The user's OWN caffeinate holds: rows that are genuinely a `caffeinate`
    /// process (isCaffeinate, fixed at classification) AND whose NATURAL bucket is
    /// "You" — regardless of any manual category override. This is the SINGLE
    /// predicate that drives BOTH the menu's count/enablement AND the kill set, so:
    ///  • the displayed "Stop N" count always equals what actually gets killed
    ///    (a non-caffeinate row overridden INTO You would otherwise inflate the
    ///    count and no-op the kill); and
    ///  • a genuine caffeinate the user re-categorized for display (overridden OUT
    ///    of You into Apps/System) stays killable.
    /// Scans all buckets because an override leaves buckets[.you].
    var ownCaffeinateRows: [AssertionRow] {
        var out: [AssertionRow] = []
        for rows in buckets.values {
            for row in rows where row.isCaffeinate && row.naturalBucket == .you {
                out.append(row)
            }
        }
        return out
    }

    /// Every process behind those rows, once each: a collapsed group row stands
    /// for several. This, not the row count, is the "Stop N" number (menu and
    /// broadcast), so N is what actually gets signalled.
    var ownCaffeinatePIDs: [Int32] {
        var seen = Set<Int32>()
        return ownCaffeinateRows.flatMap(\.pids).filter { seen.insert($0).inserted }
    }

    @discardableResult
    func killStrayCaffeinate() -> Int {
        let n = CaffeinationController.terminate(pids: ownCaffeinatePIDs)
        refresh()
        return n
    }
}

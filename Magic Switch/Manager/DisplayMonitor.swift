import AppKit
import CoreGraphics
import SwiftUI

/// Watches which displays are physically connected and fires
/// `onTriggerDisplaysConnected` when one the user marked as a switch trigger
/// (Settings → Other) comes online — the "dock the MacBook at the desk, get
/// the desk's keyboard and trackpad" feature.
///
/// Displays are identified by their CoreGraphics display UUID
/// (`CGDisplayCreateUUIDFromDisplayID`), which is stable per physical panel
/// across replugs and reboots. Vendor/model numbers would match every unit of
/// the same monitor (useless in an office full of identical displays) and
/// EDID serial numbers are unreliably populated — the UUID sidesteps both,
/// and works for any display, not just Apple's.
///
/// Only a genuine absent → present *edge* fires the trigger:
/// - Launch counts as a dock: a trigger display that's already attached when
///   the app starts fires once, after the same debounce as a live change.
/// - Reconfiguration callbacks are debounced and then *reconciled* against
///   `CGGetOnlineDisplayList`, so the remove/add churn of a resolution change
///   or a wake-time renegotiation nets out to no edge.
/// - Sleep: the present set is snapshotted at `willSleep`. For a settle
///   window after wake, a display in that snapshot re-enters silently —
///   staying docked across a sleep is not a dock, and must not steal the
///   peripherals from a peer the user switched to meanwhile. A display that
///   was *not* present at sleep still fires normally, which is exactly the
///   carry-the-MacBook-over, plug-in, lid-opens flow the feature exists for.
///
/// A trigger display also marked for wake fires when this Mac wakes with it
/// connected — the one deliberate non-edge.
final class DisplayMonitor: ObservableObject {
  // MARK: - Singleton

  static let shared = DisplayMonitor()

  // MARK: - Types & Constants

  /// An online external display: `id` is the stable CoreGraphics display
  /// UUID string, `name` the user-facing name from `NSScreen`.
  struct ExternalDisplay: Identifiable, Equatable {
    let id: String
    let name: String
    let displayID: CGDirectDisplayID
  }

  /// Persisted per-display input-switch trigger: switch peripherals to this Mac
  /// when the monitor's VCP `0x60` input transitions to `inputValue`, and to
  /// the other Mac when it transitions to `otherInputValue`.
  struct InputTrigger: Codable, Equatable {
    let name: String
    let inputValue: Int
    var otherInputValue: Int? = nil
  }

  private enum Constants {
    /// How long after the last reconfiguration callback to wait before
    /// reconciling. Display changes arrive in bursts (begin/after passes,
    /// remove+add churn); coalescing them means one reconcile sees the
    /// settled end state, so transient churn produces no edge.
    static let reconcileDebounce: TimeInterval = 2
    /// How long after wake a display that was present at sleep may re-enter
    /// the present set silently. Wake-time renegotiation (Thunderbolt docks
    /// especially) can re-enumerate a display that never physically left,
    /// seconds after `didWake` — without this window that would read as a
    /// fresh dock and grab the peripherals on every wake-while-docked.
    /// Generous on purpose: it never delays a genuine trigger (a display
    /// absent at sleep is exempt); it only shields re-appearances.
    static let wakeSettleWindow: TimeInterval = 30
    /// How long after wake a wake-display take, and the first monitor input
    /// poll, waits, so peripherals still bonded to this Mac can reconnect on
    /// their own first. Matches the store's `wakeReclaimDelay`.
    static let wakeTakeDelay: TimeInterval = 5
    /// Upper bound for `CGGetOnlineDisplayList`.
    static let maxDisplays: UInt32 = 16
    /// How often to poll VCP `0x60` when at least one online display has an
    /// input-switch trigger configured.
    static let inputPollInterval: TimeInterval = 1.5
    /// Sentinel in `lastObservedInputs` when a display is online but failed DDC/CI
    /// read (e.g. monitor stops answering DDC on an inactive port).
    static let unreadableInputSentinel = -1
    /// Failed reads in a row before a display counts as unreadable.
    static let unreadableReadsBeforeSentinel = 3
    /// How long a refused input switch is retried before it's dropped.
    static let inputSwitchRetryWindow: TimeInterval = 120
  }

  /// `@AppStorage` key for the trigger-display map (display UUID →
  /// last-known name). Referenced by the Other settings tab too, so the key
  /// string lives here as the single source of truth.
  static let triggerDisplaysDefaultsKey = "displayTriggerDisplays"

  private static let wakeTriggerDisplaysDefaultsKey = "displayTriggerWakeDisplays"
  private static let legacyTakeOnWakeDefaultsKey = "displayTriggerTakeOnWake"
  private static let inputTriggersDefaultsKey = "displayInputTriggers"
  private static let inputSwitchingEnabledDefaultsKey = "displayInputSwitchingEnabled"
  private static let sendOnInputSwitchAwayDefaultsKey = "displaySendOnInputSwitchAway"

  // MARK: - Properties

  /// External displays currently online, sorted by name — feeds the Settings
  /// rows. Updated by `reconcile()`.
  @Published private(set) var connectedDisplays: [ExternalDisplay] = []

  /// Displays the user marked as switch triggers: UUID → last-known name.
  /// The name is only a label (a remembered-but-disconnected row still needs
  /// one); matching is by UUID. Persisted.
  @Published private(set) var triggerDisplays: [String: String] = [:] {
    didSet { saveTriggerDisplays() }
  }

  /// Trigger displays that also fire when this Mac wakes with them
  /// connected. Always a subset of `triggerDisplays`' keys. Persisted.
  @Published private(set) var wakeTriggerDisplays: Set<String> = [] {
    didSet {
      UserDefaults.standard.set(
        wakeTriggerDisplays.sorted(), forKey: Self.wakeTriggerDisplaysDefaultsKey)
    }
  }

  /// Global toggle for automatic switching when a monitor's VCP `0x60` input
  /// changes. Persisted.
  @Published private(set) var isInputSwitchingEnabled: Bool = false {
    didSet {
      UserDefaults.standard.set(
        isInputSwitchingEnabled, forKey: Self.inputSwitchingEnabledDefaultsKey)
      updateInputPollTimer()
      if isInputSwitchingEnabled {
        refreshCurrentInputs()
      } else {
        lastObservedInputs.removeAll()
        unreadableStreaks.removeAll()
        refusedInputSwitches.removeAll()
      }
    }
  }

  /// Displays configured to take peripherals when their VCP `0x60` input
  /// switches to `inputValue`. Keyed by display UUID. Persisted.
  @Published private(set) var inputTriggers: [String: InputTrigger] = [:] {
    didSet {
      saveInputTriggers()
      updateInputPollTimer()
    }
  }

  /// Latest VCP `0x60` input value observed per online external display UUID.
  /// Updated when polling or when `refreshCurrentInputs()` runs.
  @Published private(set) var currentDisplayInputs: [String: Int] = [:]

  /// Every VCP `0x60` value read from each display UUID since launch; Settings
  /// offers them as the other Mac's input.
  @Published private(set) var seenDisplayInputs: [String: Set<Int>] = [:]

  /// When `true`, a configured display switching to its `otherInputValue`
  /// also triggers `onTriggerDisplayInputDeselected` to hand peripherals to the peer.
  @Published private(set) var sendOnInputSwitchAway: Bool = false {
    didSet {
      UserDefaults.standard.set(
        sendOnInputSwitchAway, forKey: Self.sendOnInputSwitchAwayDefaultsKey)
    }
  }

  @AppStorage(DisplayMonitor.triggerDisplaysDefaultsKey)
  private var triggerDisplaysData: Data = Data()

  /// Called on the main run loop with the names of trigger displays that
  /// just connected (usually one; a dock can bring up several at once), and
  /// whether they fired because this Mac woke with them connected. Returns
  /// `false` when the take can't start; within the wake settle window it's
  /// retried until the window closes.
  var onTriggerDisplaysConnected: ((_ names: [String], _ onWake: Bool) -> Bool)?

  /// Called on the main run loop when a configured display's VCP `0x60` input
  /// transitions to this Mac's target input value. Returns `false` when the
  /// take can't start; polls retry it for `Constants.inputSwitchRetryWindow`
  /// while the input stays.
  var onTriggerDisplayInputSelected: ((_ name: String, _ inputValue: Int) -> Bool)?

  /// Called on the main run loop when a configured display's VCP `0x60` input
  /// transitions to its `otherInputValue`. Returns `false` when the send can't
  /// start; polls retry it for `Constants.inputSwitchRetryWindow` while the
  /// input stays.
  var onTriggerDisplayInputDeselected: ((_ name: String, _ newInputValue: Int) -> Bool)?

  /// Display UUIDs believed present. The trigger fires only for additions to
  /// this set. Deliberately *not* rebuilt from scratch on wake — see the
  /// sleep handling below. Main-only.
  private var presentUUIDs: Set<String> = []

  /// `presentUUIDs` as of the last `willSleep` — taken before the sleep
  /// transition can churn it. Members re-appearing during the wake settle
  /// window are restorations, not docks. Main-only.
  private var presentAtSleep: Set<String> = []

  /// End of the post-wake settle window. Main-only.
  private var wakeSettleDeadline: Date = .distantPast

  /// Between `willSleep` and `didWake`; dark wakes post neither. Main-only.
  private var isAsleep = false

  /// Trigger displays refused during the wake settle window, retried until it
  /// closes. Main-only.
  private var retryDocks: Set<String> = []

  /// Set at wake; cleared once a take starts within the settle window.
  /// Main-only.
  private var wakeTakePending = false

  /// Earliest a wake-display take or a monitor input poll may start.
  /// Main-only.
  private var wakeTakeNotBefore: Date = .distantPast

  /// Debounce timer for `reconcile()`; see `Constants.reconcileDebounce`.
  private var reconcileTimer: DispatchSourceTimer?

  /// Background queue for DDC/CI I2C reads (each read sleeps ~40 ms).
  private let ddcQueue = DispatchQueue(label: "com.megamansec.magic-switch.ddc", qos: .utility)

  /// Periodic timer for VCP `0x60` input polling.
  private var inputPollTimer: DispatchSourceTimer?

  /// Last VCP `0x60` value (or `unreadableInputSentinel`) acted on per display
  /// UUID; a refused switch keeps the value before it. Kept through sleep, so
  /// a switch made while asleep fires at wake.
  private var lastObservedInputs: [String: Int] = [:]

  /// The input a display's refused switch is to, and when it was first
  /// refused. Main-only.
  private var refusedInputSwitches: [String: (input: Int, since: Date)] = [:]

  /// Failed reads in a row per display UUID.
  private var unreadableStreaks: [String: Int] = [:]

  /// `otherInputValue` of triggers turned off since launch, restored when
  /// turned back on.
  private var disabledOtherInputs: [String: Int] = [:]

  /// Prevents overlapping DDC/CI polls on `ddcQueue`. Main-only.
  private var isPollingInputs = false

  private var started = false
  private var workspaceObservers: [NSObjectProtocol] = []

  // MARK: - Lifecycle

  private init() {
    loadTriggerDisplays()
    loadWakeTriggerDisplays()
    loadInputTriggers()
  }

  /// Begin monitoring. Populates the Settings rows right away, schedules a
  /// reconcile against an empty present set (so trigger displays already
  /// attached fire), then registers for reconfiguration callbacks and the
  /// sleep/wake notifications the settle logic needs.
  func start() {
    guard !started else { return }
    started = true

    let online = Self.onlineExternalDisplays() ?? []
    connectedDisplays = online
    refreshTriggerNames(from: online)
    scheduleReconcile()
    updateInputPollTimer()
    refreshCurrentInputs()

    let refCon = Unmanaged.passUnretained(self).toOpaque()
    let error = CGDisplayRegisterReconfigurationCallback(Self.reconfigurationCallback, refCon)
    if error != .success {
      Log.app.error("DisplayMonitor: CGDisplayRegisterReconfigurationCallback failed: \(error)")
    }

    // NSWorkspace rather than IOKit on purpose: unlike `SleepMonitor` we
    // don't need to hold the power transition, only to bracket it — the
    // snapshot is instantaneous and the settle window absorbs ordering slack.
    let center = NSWorkspace.shared.notificationCenter
    workspaceObservers.append(
      center.addObserver(
        forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
      ) { [weak self] _ in self?.noteWillSleep() })
    workspaceObservers.append(
      center.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in self?.noteDidWake() })
  }

  deinit {
    // The shared instance lives for the process; this is defensive only.
    if started {
      CGDisplayRemoveReconfigurationCallback(
        Self.reconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
    }
    let center = NSWorkspace.shared.notificationCenter
    for observer in workspaceObservers { center.removeObserver(observer) }
  }

  // MARK: - Trigger Configuration

  /// Mark (or, with `false`, unmark) the display with `id` as a switch
  /// trigger. `name` is remembered so the Settings row keeps its label while
  /// the display is disconnected. Persisted immediately via the
  /// `triggerDisplays` didSet. Main-thread (Settings UI) only.
  func setTriggerEnabled(_ enabled: Bool, id: String, name: String) {
    if enabled {
      triggerDisplays[id] = name
    } else {
      triggerDisplays.removeValue(forKey: id)
      wakeTriggerDisplays.remove(id)
    }
  }

  /// Make the trigger display with `id` also fire when this Mac wakes with it
  /// connected. No-op for a display that isn't a trigger. Main-thread only.
  func setTakeOnWake(_ enabled: Bool, id: String) {
    if enabled {
      guard triggerDisplays[id] != nil else { return }
      wakeTriggerDisplays.insert(id)
    } else {
      wakeTriggerDisplays.remove(id)
    }
  }

  /// Enable or disable automatic switching on monitor input changes.
  /// Main-thread only.
  func setInputSwitchingEnabled(_ enabled: Bool) {
    isInputSwitchingEnabled = enabled
  }

  /// Enable or disable sending peripherals to the peer when a configured
  /// display switches to the other Mac's input. Main-thread only.
  func setSendOnInputSwitchAway(_ enabled: Bool) {
    sendOnInputSwitchAway = enabled
  }

  /// Configure (or with `nil`, remove) an input-switch trigger for `id`.
  /// When set, `DisplayMonitor` polls VCP `0x60` while the display is online
  /// and fires `onTriggerDisplayInputSelected` whenever the input transitions
  /// to `inputValue`. Main-thread only.
  func setInputTrigger(id: String, name: String, inputValue: Int?) {
    refusedInputSwitches.removeValue(forKey: id)
    if let inputValue {
      var other = inputTriggers[id]?.otherInputValue ?? disabledOtherInputs[id]
      if other == inputValue { other = nil } else { disabledOtherInputs.removeValue(forKey: id) }
      inputTriggers[id] = InputTrigger(name: name, inputValue: inputValue, otherInputValue: other)
      // Seed with the latest observed input so enabling the trigger doesn't
      // fire immediately while already on that input.
      if let current = currentDisplayInputs[id] {
        lastObservedInputs[id] = current
      }
    } else {
      disabledOtherInputs[id] = inputTriggers[id]?.otherInputValue
      inputTriggers.removeValue(forKey: id)
      lastObservedInputs.removeValue(forKey: id)
      unreadableStreaks.removeValue(forKey: id)
    }
  }

  /// Make the input `id` is on now its trigger input: the last reading right
  /// away, corrected by a fresh read. Main-thread only.
  func setInputTriggerToCurrentInput(id: String, name: String) {
    let shown = currentDisplayInputs[id]
    if let shown { setInputTrigger(id: id, name: name, inputValue: shown) }
    guard MonitorInputService.isSupported,
      let display = connectedDisplays.first(where: { $0.id == id })
    else { return }
    ddcQueue.async { [weak self] in
      let value = MonitorInputService.readInputSource(for: display.displayID)
      DispatchQueue.main.async {
        guard let self, let value, self.connectedDisplays.contains(where: { $0.id == id }),
          let trigger = self.inputTriggers[id], trigger.inputValue == shown,
          value != trigger.otherInputValue
        else { return }
        self.currentDisplayInputs[id] = value
        self.seenDisplayInputs[id, default: []].insert(value)
        self.setInputTrigger(id: id, name: name, inputValue: value)
      }
    }
  }

  /// Set (or with `nil`, clear) the input `id` is on while it shows the other
  /// Mac. Main-thread only.
  func setOtherMacInput(id: String, inputValue: Int?) {
    guard let trigger = inputTriggers[id] else { return }
    disabledOtherInputs.removeValue(forKey: id)
    inputTriggers[id] = InputTrigger(
      name: trigger.name, inputValue: trigger.inputValue, otherInputValue: inputValue)
  }

  /// Read VCP `0x60` once for all currently online external displays so the
  /// Settings UI can show their live input values. Main-thread only.
  func refreshCurrentInputs() {
    guard MonitorInputService.isSupported, isInputSwitchingEnabled, !isAsleep else { return }
    let displays = connectedDisplays
    guard !displays.isEmpty else { return }
    ddcQueue.async { [weak self] in
      var readings: [String: Int] = [:]
      for display in displays {
        if let value = MonitorInputService.readInputSource(for: display.displayID) {
          readings[display.id] = value
        }
      }
      DispatchQueue.main.async {
        guard let self else { return }
        let onlineIDs = Set(self.connectedDisplays.map { $0.id })
        for display in displays where onlineIDs.contains(display.id) {
          if let value = readings[display.id] {
            self.currentDisplayInputs[display.id] = value
            self.seenDisplayInputs[display.id, default: []].insert(value)
          } else {
            self.currentDisplayInputs.removeValue(forKey: display.id)
          }
        }
      }
    }
  }

  // MARK: - Reconfiguration Handling

  /// The C callback can't capture context, so `self` is recovered from the
  /// `userInfo` we registered with. It fires at least twice per change (a
  /// begin pass and an after pass, per display); every non-begin pass just
  /// (re)schedules the debounced reconcile — presence diffing does the rest,
  /// so the per-display add/remove flags don't need interpreting here.
  private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = {
    _, flags, userInfo in
    guard !flags.contains(.beginConfigurationFlag), let userInfo = userInfo else { return }
    let monitor = Unmanaged<DisplayMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async { monitor.scheduleReconcile() }
  }

  /// Re-read the online displays right now, bypassing the debounce. Wired to
  /// the Settings section's refresh button and its onAppear, so the list is
  /// current the moment the user looks. Runs the same reconcile as the event
  /// path — a pending genuine dock edge fires now instead of a beat later.
  /// Main-thread only.
  func refreshNow() {
    guard started else { return }
    reconcile()
    refreshCurrentInputs()
  }

  private func scheduleReconcile() {
    reconcileTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + Constants.reconcileDebounce)
    timer.setEventHandler { [weak self] in self?.reconcile() }
    timer.resume()
    reconcileTimer = timer
  }

  /// Diff the online displays against `presentUUIDs` (runs on main).
  /// Additions are dock edges unless the wake settle window says they're
  /// re-appearances; removals just leave the set — undocking takes no action
  /// (closing the lid usually follows, and the sleep handoff owns that).
  private func reconcile() {
    reconcileTimer?.cancel()
    reconcileTimer = nil

    guard !isAsleep else { return }
    guard let online = Self.onlineExternalDisplays() else {
      scheduleReconcile()
      return
    }
    ddcQueue.async { MonitorInputService.forgetServices() }
    let settling = Date() < wakeSettleDeadline
    if !settling { retryDocks.removeAll() }
    let onlineIDs = Set(online.map { $0.id })
    let appeared = onlineIDs.subtracting(presentUUIDs).union(retryDocks)
    presentUUIDs = onlineIDs
    if connectedDisplays != online {
      connectedDisplays = online
      lastObservedInputs = lastObservedInputs.filter { onlineIDs.contains($0.key) }
      unreadableStreaks = unreadableStreaks.filter { onlineIDs.contains($0.key) }
      refusedInputSwitches = refusedInputSwitches.filter { onlineIDs.contains($0.key) }
      currentDisplayInputs = currentDisplayInputs.filter { onlineIDs.contains($0.key) }
      updateInputPollTimer()
    }
    refreshTriggerNames(from: online)

    let docked = online.filter { display in
      appeared.contains(display.id)
        && triggerDisplays[display.id] != nil
        && !(settling && presentAtSleep.contains(display.id))
    }
    let wakeDisplays = online.filter { wakeTriggerDisplays.contains($0.id) }
    let onWake = docked.isEmpty && settling && wakeTakePending && !wakeDisplays.isEmpty
    if onWake, Date() < wakeTakeNotBefore {
      scheduleReconcile()
      return
    }
    let triggered = onWake ? wakeDisplays : docked
    guard !triggered.isEmpty else { return }
    Log.app.notice(
      "DisplayMonitor: trigger display(s) \(onWake ? "present at wake" : "connected"): \(triggered.map { $0.name })"
    )
    if onTriggerDisplaysConnected?(triggered.map { $0.name }, onWake) == true {
      retryDocks = []
      wakeTakePending = false
    } else if settling {
      retryDocks = Set(docked.map { $0.id })
      scheduleReconcile()
    }
  }

  // MARK: - Sleep Handling

  /// Snapshot what's present *before* the sleep transition churns it, and
  /// hold reconciles until wake — acting before then would race the
  /// radio/network teardown. Whatever really changed is re-observed by the
  /// wake reconcile; that includes a display plugged in moments before the
  /// lid closed, which (correctly) fires at wake because this pre-churn
  /// snapshot doesn't contain it.
  private func noteWillSleep() {
    reconcileTimer?.cancel()
    reconcileTimer = nil
    inputPollTimer?.cancel()
    inputPollTimer = nil
    isAsleep = true
    retryDocks = []
    presentAtSleep = presentUUIDs
    unreadableStreaks.removeAll()
  }

  /// Open the settle window and force a reconcile: if the display picture
  /// changed while we slept there may be no further callback to prompt one,
  /// and a reconcile cancelled by `noteWillSleep` must not stay lost.
  private func noteDidWake() {
    isAsleep = false
    wakeTakePending = true
    wakeTakeNotBefore = Date().addingTimeInterval(Constants.wakeTakeDelay)
    wakeSettleDeadline = Date().addingTimeInterval(Constants.wakeSettleWindow)
    scheduleReconcile()
    updateInputPollTimer()
  }

  // MARK: - Input Polling

  private func updateInputPollTimer() {
    guard started, isInputSwitchingEnabled, MonitorInputService.isSupported, !isAsleep else {
      inputPollTimer?.cancel()
      inputPollTimer = nil
      return
    }
    let hasActiveTargets = connectedDisplays.contains { inputTriggers[$0.id] != nil }
    guard hasActiveTargets else {
      inputPollTimer?.cancel()
      inputPollTimer = nil
      return
    }
    guard inputPollTimer == nil else { return }

    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(
      deadline: .now() + Constants.inputPollInterval,
      repeating: Constants.inputPollInterval,
      leeway: .milliseconds(300))
    timer.setEventHandler { [weak self] in self?.pollInputs() }
    timer.resume()
    inputPollTimer = timer
  }

  private func pollInputs() {
    guard !isAsleep, !isPollingInputs, Date() >= wakeTakeNotBefore else { return }
    let targets = connectedDisplays.filter { inputTriggers[$0.id] != nil }
    guard !targets.isEmpty else {
      updateInputPollTimer()
      return
    }

    isPollingInputs = true
    ddcQueue.async { [weak self] in
      var results: [(ExternalDisplay, Int?)] = []
      for display in targets {
        results.append((display, MonitorInputService.readInputSource(for: display.displayID)))
      }

      DispatchQueue.main.async {
        guard let self else { return }
        self.isPollingInputs = false
        guard !self.isAsleep, self.isInputSwitchingEnabled else { return }
        let onlineIDs = Set(self.connectedDisplays.map { $0.id })

        for (display, current) in results {
          guard onlineIDs.contains(display.id), let trigger = self.inputTriggers[display.id]
          else { continue }
          let targetValue = trigger.inputValue
          let observed: Int
          if let current {
            self.currentDisplayInputs[display.id] = current
            self.seenDisplayInputs[display.id, default: []].insert(current)
            self.unreadableStreaks.removeValue(forKey: display.id)
            observed = current
          } else {
            let streak = (self.unreadableStreaks[display.id] ?? 0) + 1
            self.unreadableStreaks[display.id] = streak
            guard streak >= Constants.unreadableReadsBeforeSentinel else { continue }
            self.currentDisplayInputs.removeValue(forKey: display.id)
            observed = Constants.unreadableInputSentinel
          }
          // Seed on the first read rather than firing spuriously.
          guard let previous = self.lastObservedInputs[display.id] else {
            self.lastObservedInputs[display.id] = observed
            continue
          }
          let refused = self.refusedInputSwitches[display.id]
          var handled = true
          if let refused, refused.input == observed,
            Date().timeIntervalSince(refused.since) >= Constants.inputSwitchRetryWindow
          {
            Log.app.notice("DisplayMonitor: \(display.name) input switch to \(observed) dropped")
          } else if previous != targetValue && observed == targetValue {
            handled = self.onTriggerDisplayInputSelected?(display.name, targetValue) != false
            if handled {
              Log.app.notice(
                "DisplayMonitor: \(display.name) input switched (\(previous) -> \(targetValue))"
              )
            }
          } else if self.sendOnInputSwitchAway, let other = trigger.otherInputValue,
            previous != other, observed == other
          {
            handled = self.onTriggerDisplayInputDeselected?(display.name, observed) != false
            if handled {
              Log.app.notice(
                "DisplayMonitor: \(display.name) input switched away (\(previous) -> \(observed))"
              )
            }
          }
          if handled {
            self.lastObservedInputs[display.id] = observed
            self.refusedInputSwitches.removeValue(forKey: display.id)
          } else if refused?.input != observed {
            self.refusedInputSwitches[display.id] = (observed, Date())
          }
        }
      }
    }
  }

  // MARK: - Display Enumeration

  /// Online external displays, by stable UUID, sorted by name. "Online"
  /// (`CGGetOnlineDisplayList`) deliberately includes mirrored and sleeping
  /// displays — presence is about the cable, not what's drawn. Built-in
  /// panels are excluded: they can't be docked, so they can't be triggers.
  /// `nil` when the list can't be read.
  private static func onlineExternalDisplays() -> [ExternalDisplay]? {
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(Constants.maxDisplays))
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(Constants.maxDisplays, &ids, &count) == .success else {
      Log.app.error("DisplayMonitor: CGGetOnlineDisplayList failed")
      return nil
    }
    let displays: [ExternalDisplay] = ids.prefix(Int(count)).compactMap { id in
      guard CGDisplayIsBuiltin(id) == 0 else { return nil }
      guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else {
        // Virtual/headless entries can lack a UUID; they can't be triggers.
        return nil
      }
      return ExternalDisplay(
        id: CFUUIDCreateString(nil, uuid) as String,
        name: displayName(for: id),
        displayID: id)
    }
    return displays.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// User-facing name for a display, from the matching `NSScreen`. A display
  /// that's online but not active has no screen; fall back to a generic label.
  private static let fallbackDisplayName = String(localized: "External Display")

  private static func displayName(for id: CGDirectDisplayID) -> String {
    let match = NSScreen.screens.first { screen in
      let key = NSDeviceDescriptionKey("NSScreenNumber")
      return (screen.deviceDescription[key] as? NSNumber)?.uint32Value == id
    }
    return match?.localizedName ?? fallbackDisplayName
  }

  // MARK: - Persistence

  /// Keep remembered names in sync with what the OS reports, so a renamed or
  /// re-localized display doesn't leave a stale label in Settings. The
  /// generic fallback never replaces a real name: a display that is online
  /// but has no screen (mirrored, asleep) still has the name it had before.
  private func refreshTriggerNames(from online: [ExternalDisplay]) {
    var updated = triggerDisplays
    for display in online
    where updated[display.id] != nil && updated[display.id] != display.name
      && display.name != Self.fallbackDisplayName
    {
      updated[display.id] = display.name
    }
    if updated != triggerDisplays { triggerDisplays = updated }

    var updatedInputs = inputTriggers
    for display in online
    where updatedInputs[display.id] != nil && updatedInputs[display.id]?.name != display.name
      && display.name != Self.fallbackDisplayName
    {
      if let existing = updatedInputs[display.id] {
        updatedInputs[display.id] = InputTrigger(
          name: display.name, inputValue: existing.inputValue,
          otherInputValue: existing.otherInputValue)
      }
    }
    if updatedInputs != inputTriggers { inputTriggers = updatedInputs }
  }

  private func saveTriggerDisplays() {
    do {
      triggerDisplaysData = try JSONEncoder().encode(triggerDisplays)
    } catch {
      Log.app.error("Failed to save trigger displays: \(error)")
    }
  }

  private func loadTriggerDisplays() {
    guard !triggerDisplaysData.isEmpty else { return }
    do {
      triggerDisplays = try JSONDecoder().decode([String: String].self, from: triggerDisplaysData)
    } catch {
      Log.app.error("Failed to load trigger displays: \(error)")
    }
  }

  private func loadWakeTriggerDisplays() {
    let defaults = UserDefaults.standard
    var stored = Set(defaults.stringArray(forKey: Self.wakeTriggerDisplaysDefaultsKey) ?? [])
    if defaults.bool(forKey: Self.legacyTakeOnWakeDefaultsKey) {
      stored.formUnion(triggerDisplays.keys)
    }
    defaults.removeObject(forKey: Self.legacyTakeOnWakeDefaultsKey)
    wakeTriggerDisplays = stored.intersection(triggerDisplays.keys)
  }

  private func saveInputTriggers() {
    do {
      let data = try JSONEncoder().encode(inputTriggers)
      UserDefaults.standard.set(data, forKey: Self.inputTriggersDefaultsKey)
    } catch {
      Log.app.error("Failed to save input triggers: \(error)")
    }
  }

  private func loadInputTriggers() {
    isInputSwitchingEnabled = UserDefaults.standard.bool(
      forKey: Self.inputSwitchingEnabledDefaultsKey)
    sendOnInputSwitchAway = UserDefaults.standard.bool(
      forKey: Self.sendOnInputSwitchAwayDefaultsKey)
    guard let data = UserDefaults.standard.data(forKey: Self.inputTriggersDefaultsKey) else {
      return
    }
    do {
      inputTriggers = try JSONDecoder().decode([String: InputTrigger].self, from: data)
    } catch {
      Log.app.error("Failed to load input triggers: \(error)")
    }
  }
}

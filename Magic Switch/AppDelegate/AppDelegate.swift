import Cocoa
import Combine
import CoreBluetooth
import SwiftUI
import UserNotifications

/// Application delegate handling lifecycle and UI setup
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate,
  UNUserNotificationCenterDelegate
{
  // MARK: - Dependencies

  private let networkStore = NetworkDeviceStore.shared
  private let bluetoothStore = BluetoothPeripheralStore.shared
  /// Fires the automatic full-set take when a display the user marked as a
  /// switch trigger (Settings → Other) connects to this Mac.
  private let displayMonitor = DisplayMonitor.shared

  // MARK: - UI Components

  private var statusItem: NSStatusItem!
  /// The AppKit view hosted by the dropdown menu's single item. Kept so it can
  /// be re-measured each time the menu opens.
  private var dropdownContentView: DropdownContentView?
  private var bluetoothStateObserver: AnyCancellable?
  private var pairingObserver: AnyCancellable?
  private var peripheralsObserver: AnyCancellable?
  private var windowCloseObserver: NSObjectProtocol?
  private var windowShownObservers: [NSObjectProtocol] = []
  private var lastBluetoothState: CBManagerState = .unknown
  private var sleepObserver: NSObjectProtocol?
  private var wakeObserver: NSObjectProtocol?
  /// True between `willSleepNotification` and `didWakeNotification`. Dark
  /// wakes never post `didWake`, so this stays set across overnight
  /// maintenance wakes.
  private var isSystemSleeping = false
  /// Radio state captured at `willSleep`, gating the wake recheck.
  private var bluetoothWasOnBeforeSleep = false
  private var wakeBluetoothRecheck: DispatchWorkItem?
  private static let bluetoothOffNotificationID = "bluetooth-off"
  /// How long after a real wake to wait before deciding Bluetooth is
  /// genuinely off — the radio takes a moment to power back up.
  private static let bluetoothWakeGrace: TimeInterval = 3
  /// How long the Dock icon outlives the last window, so a window that
  /// replaces it right away (Sparkle swaps its update windows) doesn't blink it.
  private static let dockIconGrace: TimeInterval = 0.3
  /// Cached Settings window controller. We host `SettingsView` in a manual
  /// `NSWindow` rather than going through SwiftUI's `Settings` scene because
  /// the scene's `showSettingsWindow:` action silently fails to produce a
  /// visible window in this app (LSUIElement + `.accessory`).
  private var settingsWindowController: NSWindowController?
  /// The Settings window's content view; empty while the window is closed.
  private var settingsHostingView: NSHostingView<SettingsWindowContent>?
  /// Set true by `quitFromStatusBar(_:)` immediately before invoking
  /// `terminate(_:)`. `applicationShouldTerminate(_:)` checks this to
  /// distinguish "user picked Quit from our menu-bar menu" (real exit)
  /// from "user pressed Cmd+Q with Settings focused or chose Quit from
  /// the Dock" (just close the window, keep running).
  private var quitFromStatusBarMenu = false
  /// Token for the `.magicSwitchReceivedPing` observer registered in
  /// `setupPingFlashObserver`.
  private var pingObserver: NSObjectProtocol?
  /// Resets the status-bar icon back to its real state after a Ping flash.
  private var pingFlashTimer: DispatchSourceTimer?
  /// Observers for inbound full-set peripheral-handoff posts from
  /// `IncomingConnection`.
  private var transferReceiveObserver: NSObjectProtocol?
  private var transferReleaseObserver: NSObjectProtocol?
  /// Same, for single-peripheral switches — posted both by the local
  /// per-peripheral senders and by the incoming `.connectOne` /
  /// `.unregisterOne` handlers.
  private var transferIncomingOneObserver: NSObjectProtocol?
  private var transferOutgoingOneObserver: NSObjectProtocol?
  /// Direction the status-bar icon should currently advertise. `idle` falls
  /// through to the normal/needs-attention logic in `refreshStatusBarIcon`.
  private enum TransferState {
    case idle
    case sending  // peripherals are leaving this Mac
    case receiving  // peripherals are arriving at this Mac
  }
  private var transferState: TransferState = .idle
  /// When the current transfer state was latched by `beginTransferHold`.
  /// Non-nil only for held transfers — the ones that end by observing the
  /// store's per-peripheral transitions rather than by an explicit
  /// `endTransfer()` from the operation's own completion.
  private var transferLatchedAt: Date?
  /// Re-checks a held transfer for settlement (see `maybeEndHeldTransfer`).
  private var transferAutoEndTimer: DispatchSourceTimer?
  /// Ends a held transfer via `maybeEndHeldTransfer` when the store's
  /// per-peripheral states change.
  private var transferSettleObserver: AnyCancellable?
  /// How long a held transfer keeps its icon with nothing transitioning
  /// yet: covers the gap between the latching notification and the first
  /// `connecting`/`releasing` flip (a network round trip at most), and
  /// doubles as the floor so a no-op transfer still flashes feedback.
  /// Matches the previous fixed-window revert, so the degenerate case
  /// where nothing ever transitions behaves exactly as before.
  private static let transferSettleGrace: TimeInterval = 5
  /// Backstop for a held transfer whose rows never settle — a `.releasing`
  /// row has no watchdog of its own, unlike `.connecting`'s 60s pair
  /// watchdog. Sized to outlast that pair watchdog with slack.
  private static let transferHardCap: TimeInterval = 90

  // MARK: - Lifecycle Methods

  func applicationDidFinishLaunching(_ notification: Notification) {
    setupNotifications()
    setupBluetooth()
    setupSleepWakeTracking()
    setupStatusBar()
    setupActivationPolicyTracking()
    setupPingFlashObserver()
    setupTransferObservers()
    setupDisplayTrigger()
    setupHotkey()
    #if !APP_STORE
      UpdateChecker.shared.start()
    #endif
  }

  /// Fires when the user clicks the Dock icon. If a window is already
  /// visible AppKit will bring it forward (return true). If not, the Dock
  /// icon only exists because Settings was open recently — reopen it,
  /// since that's the only useful action there is for this menu-bar app.
  func applicationShouldHandleReopen(
    _ sender: NSApplication, hasVisibleWindows flag: Bool
  ) -> Bool {
    if !flag {
      openSettingsWindow(sender)
      return false
    }
    return true
  }

  /// Decide whether a `terminate(_:)` request should actually exit.
  ///
  /// - Status-bar menu → Quit: real exit (the flag is set in `quitFromStatusBar`).
  /// - System-initiated (logout / shutdown / restart): real exit.
  /// - Another app's quit AppleEvent (Homebrew, `osascript`): real exit.
  /// - Anything else (Cmd+Q while Settings focused, right-click Dock → Quit,
  ///   etc.): cancel the terminate, just close Settings and drop the Dock
  ///   icon. This is the "Magic Switch lives in the menu bar; the Dock entry
  ///   is only there while Settings is open" mental model the user wants.
  func applicationShouldTerminate(
    _ sender: NSApplication
  ) -> NSApplication.TerminateReply {
    if quitFromStatusBarMenu { return .terminateNow }
    if Self.isSystemInitiatedQuit() {
      if Self.quitReason == kAEShutDown { bluetoothStore.handOffForShutdown() }
      return .terminateNow
    }
    if Self.isExternalQuitRequest() { return .terminateNow }
    // Close the Settings window and its sheets. Sparkle's windows are left
    // for the user to close, because closing them in code skips Sparkle's
    // handling of the user's choice. Dropping the Dock icon here, unless one
    // of them is still open, makes it disappear at once rather than after
    // the close observer's grace period.
    if let settingsWindow = settingsWindowController?.window {
      for window in settingsWindow.sheets + [settingsWindow] where window.isVisible {
        window.close()
      }
    }
    dropDockIconIfNoWindow()
    return .terminateCancel
  }

  /// True when the current AppleEvent reason is logout / shutdown / restart.
  /// Without this check we'd block the system from quitting us during
  /// shutdown, which can hang the logout flow.
  private static func isSystemInitiatedQuit() -> Bool {
    guard let reason = quitReason else { return false }
    return reason == kAELogOut
      || reason == kAEReallyLogOut
      || reason == kAEShowRestartDialog
      || reason == kAEShowShutdownDialog
      || reason == kAERestart
      || reason == kAEShutDown
  }

  /// The current AppleEvent's quit reason, such as `kAEShutDown`.
  private static var quitReason: OSType? {
    NSAppleEventManager.shared().currentAppleEvent?
      .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
  }

  /// True when another app sent the quit AppleEvent. The Dock's Quit doesn't
  /// count.
  private static func isExternalQuitRequest() -> Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      event.eventClass == AEEventClass(kCoreEventClass),
      event.eventID == AEEventID(kAEQuitApplication),
      let senderPID = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?
        .int32Value
    else { return false }
    return !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
      .contains { $0.processIdentifier == senderPID }
  }

  /// Status-bar menu's Quit handler. Sets the "real quit" flag so
  /// `applicationShouldTerminate` lets us exit.
  @objc func quitFromStatusBar(_ sender: Any?) {
    quitFromStatusBarMenu = true
    NSApp.terminate(sender)
  }

  deinit {
    if let token = windowCloseObserver {
      NotificationCenter.default.removeObserver(token)
    }
    for token in windowShownObservers {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = pingObserver {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = transferReceiveObserver {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = transferReleaseObserver {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = transferIncomingOneObserver {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = transferOutgoingOneObserver {
      NotificationCenter.default.removeObserver(token)
    }
    if let token = sleepObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
    if let token = wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
  }

  // MARK: - Setup Methods

  private func setupNotifications() {
    // macOS only routes notification clicks — including one that relaunches
    // the app — to a delegate installed before launch finishes.
    UNUserNotificationCenter.current().delegate = self
    NotificationManager.requestAuthorizationIfNeeded()
  }

  private func setupBluetooth() {
    bluetoothStateObserver = BluetoothManager.shared.$state
      .receive(on: DispatchQueue.main)
      .sink { [weak self] state in
        self?.handleBluetoothStateChange(state)
        self?.refreshStatusBarIcon()
      }
    pairingObserver = PairingStore.shared.$isPaired
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.refreshStatusBarIcon()
      }
    peripheralsObserver = bluetoothStore.$peripherals
      .combineLatest(bluetoothStore.$connectionStates) {
        BluetoothPeripheralStore.presence(of: $0, connectionStates: $1)
      }
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.refreshStatusBarIcon()
      }
    BluetoothManager.shared.setup()
  }

  private func handleBluetoothStateChange(_ state: CBManagerState) {
    defer { lastBluetoothState = state }
    // Only notify on transitions into a problematic state, not on every
    // delegate fire (which includes the initial .unknown → .poweredOn).
    guard state != lastBluetoothState else { return }
    switch state {
    case .poweredOff:
      // Every maintenance dark wake cycles the radio through a genuine new
      // transition into `.poweredOff`, so the dedupe above can't help here.
      if !isSystemSleeping {
        Self.showBluetoothOffNotification()
      }
    case .unauthorized:
      NotificationManager.showNotification(
        title: String(localized: "Bluetooth Permission Needed"),
        body: String(
          localized: "Allow Magic Switch in System Settings → Privacy & Security → Bluetooth.",
          comment: "System Settings → Privacy & Security → Bluetooth is a macOS UI path")
      )
    case .unsupported:
      NotificationManager.showNotification(
        title: String(localized: "Bluetooth Unsupported"),
        body: String(
          localized: "This Mac does not support the Bluetooth features Magic Switch needs.")
      )
    case .poweredOn:
      // The radio is back; retire a delivered "Bluetooth Off" alert.
      NotificationManager.removeNotification(identifier: Self.bluetoothOffNotificationID)
      // The store's init-time snapshot bails while the radio reads off (e.g.
      // a login-item launch), and already-connected peripherals fire no new
      // connect event — re-resolve connection states now that it's up.
      bluetoothStore.fetchConnectedPeripherals()
    case .resetting, .unknown:
      break
    @unknown default:
      break
    }
  }

  /// Track system sleep so `.poweredOff` transitions during sleep stay silent.
  private func setupSleepWakeTracking() {
    let center = NSWorkspace.shared.notificationCenter
    sleepObserver = center.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.isSystemSleeping = true
      self.bluetoothWasOnBeforeSleep = BluetoothManager.shared.state == .poweredOn
      self.wakeBluetoothRecheck?.cancel()
      self.wakeBluetoothRecheck = nil
    }
    wakeObserver = center.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.isSystemSleeping = false
      // Only when sleep began with the radio on: the recheck exists for a
      // radio that fails to come back, not to re-nag on every wake a user
      // who keeps Bluetooth off.
      if self.bluetoothWasOnBeforeSleep {
        self.scheduleWakeBluetoothRecheck()
      }
    }
  }

  /// If Bluetooth fails to come back after a real wake, the state was already
  /// `.poweredOff` during sleep, so no new transition fires and
  /// `handleBluetoothStateChange` stays quiet. Re-check once instead.
  private func scheduleWakeBluetoothRecheck() {
    wakeBluetoothRecheck?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, !self.isSystemSleeping else { return }
      self.wakeBluetoothRecheck = nil
      if BluetoothManager.shared.state == .poweredOff {
        Self.showBluetoothOffNotification()
      }
    }
    wakeBluetoothRecheck = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.bluetoothWakeGrace, execute: work)
  }

  private static func showBluetoothOffNotification() {
    NotificationManager.showNotification(
      title: String(localized: "Bluetooth Off"),
      body: String(localized: "Magic Switch can't switch peripherals while Bluetooth is off."),
      identifier: bluetoothOffNotificationID
    )
  }

  private func setupStatusBar() {
    NSApp.setActivationPolicy(.accessory)

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    // A tracked status-item NSMenu (not a popover): it keeps the menu bar
    // revealed over full-screen Spaces and never activates the app. Its first
    // item hosts an AppKit `DropdownContentView` whose controls consume the
    // mouse-up, so clicks don't dismiss it — the dropdown stays open while a
    // peripheral pairs. (SwiftUI controls don't track inside a menu.)
    statusItem.menu = makeDropdownMenu()
    refreshStatusBarIcon()
  }

  /// Build the status-item dropdown: an `NSMenu` whose first item hosts the
  /// AppKit `DropdownContentView`. The view drives switch actions directly;
  /// Settings / Quit route back through the delegate.
  private func makeDropdownMenu() -> NSMenu {
    let menu = NSMenu()
    menu.delegate = self
    let item = NSMenuItem()
    let content = DropdownContentView(
      onSwitchMac: { [weak self] device in self?.performSwitch(with: device) },
      onOpenSettings: { [weak self] in self?.openSettingsWindow(nil) },
      onQuit: { [weak self] in self?.quitFromStatusBar(nil) })
    content.updateFrameToFit()
    item.view = content
    menu.addItem(item)
    if !DropdownContentView.hostsAppActions {
      let settingsItem = NSMenuItem(
        title: String(localized: "Settings…"), action: #selector(openSettingsWindow(_:)),
        keyEquivalent: ",")
      settingsItem.target = self
      menu.addItem(settingsItem)
      let quitItem = NSMenuItem(
        title: String(localized: "Quit"), action: #selector(quitFromStatusBar(_:)),
        keyEquivalent: "q")
      quitItem.target = self
      menu.addItem(quitItem)
    }
    dropdownContentView = content
    return menu
  }

  /// Refresh reachability + rebuild the hosted view just before the dropdown
  /// opens. Probe results land asynchronously and re-render the open menu.
  func menuWillOpen(_ menu: NSMenu) {
    networkStore.refreshReachability()
    // Re-read paired devices so a peripheral renamed in System Settings (and
    // its icon) refreshes in the dropdown without needing to open Settings.
    BluetoothPeripheralStore.shared.fetchConnectedPeripherals()
    dropdownContentView?.menuWillOpen()
  }

  func menuDidClose(_ menu: NSMenu) {
    dropdownContentView?.menuDidClose()
  }

  /// `NSImage(named:)` returns the shared cache instance — never mutate it,
  /// copy first.
  private static let statusBarGlyph = NSImage(named: "StatusBarIcon")

  /// The idle glyph, template-tinted like every other state the icon shows.
  private static let statusBarIdleIcon: NSImage? = {
    guard let icon = statusBarGlyph?.copy() as? NSImage else { return nil }
    icon.size = NSSize(width: 24, height: 24)
    icon.isTemplate = true
    return icon
  }()

  /// The idle glyph knocked out of a filled rounded square — the Control
  /// Center "engaged" look — shown while peripherals are connected to this
  /// Mac. Composited from the same asset so the two states can't drift.
  private static let statusBarConnectedIcon: NSImage? = {
    guard let glyph = statusBarGlyph?.copy() as? NSImage else { return nil }
    let icon = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { rect in
      NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 4), xRadius: 5, yRadius: 5).fill()
      glyph.draw(
        in: rect.insetBy(dx: 3, dy: 3), from: .zero, operation: .destinationOut, fraction: 1)
      return true
    }
    icon.isTemplate = true
    return icon
  }()

  /// Updates the menu-bar icon based on transfer state (highest priority),
  /// then Pairing + Bluetooth state. Transfer state shows arrow icons so
  /// the user can tell at a glance that peripherals are moving, and in
  /// which direction. When the app cannot function (unpaired, Bluetooth
  /// off, etc.) we show a triangle exclamation mark instead. When idle,
  /// the icon gains a filled background while peripherals are connected
  /// to this Mac.
  private func refreshStatusBarIcon() {
    guard let button = statusItem?.button else { return }

    let needsAttention =
      !PairingStore.shared.isPaired
      || (BluetoothManager.shared.state != .poweredOn
        && BluetoothManager.shared.state != .unknown)

    // A transfer arrow or attention icon forfeits an in-flight ping flash —
    // that state change is more important to surface. Routine connection
    // churn must not: the idle branch below leaves the bell alone.
    if transferState != .idle || needsAttention {
      pingFlashTimer?.cancel()
      pingFlashTimer = nil
    }

    switch transferState {
    case .sending:
      let img = NSImage(
        systemSymbolName: "arrow.up.right.circle.fill",
        accessibilityDescription: String(localized: "Sending peripherals to the other Mac"))
      img?.isTemplate = true
      button.image = img
      button.toolTip = String(localized: "Sending peripherals to the other Mac…")
      button.setAccessibilityLabel(button.toolTip ?? "")
      return
    case .receiving:
      let img = NSImage(
        systemSymbolName: "arrow.down.left.circle.fill",
        accessibilityDescription: String(localized: "Receiving peripherals from the other Mac"))
      img?.isTemplate = true
      button.image = img
      button.toolTip = String(localized: "Receiving peripherals from the other Mac…")
      button.setAccessibilityLabel(button.toolTip ?? "")
      return
    case .idle:
      break
    }

    let tooltip = statusBarTooltip()
    if needsAttention {
      let image = NSImage(
        systemSymbolName: "exclamationmark.triangle.fill",
        accessibilityDescription: String(localized: "Magic Switch needs attention"))
      image?.isTemplate = true
      button.image = image
    } else if pingFlashTimer == nil {
      let connected = bluetoothStore.peripheralPresence == .connectedHere
      if let image = connected ? Self.statusBarConnectedIcon : Self.statusBarIdleIcon {
        button.image = image
      }
    }
    button.toolTip = tooltip
    button.setAccessibilityLabel(tooltip)
  }

  /// Set the transfer-direction icon for the duration of a transfer.
  /// Sender uses this directly and clears it via `endTransfer()` when the
  /// secure-channel exchange completes (success or failure-with-rollback).
  private func beginTransfer(_ state: TransferState) {
    transferAutoEndTimer?.cancel()
    transferAutoEndTimer = nil
    transferLatchedAt = nil
    transferState = state
    refreshStatusBarIcon()
  }

  /// Same as `beginTransfer`, but ends by observation instead of an
  /// explicit completion: the icon holds while any registered peripheral
  /// is still `connecting`/`releasing` and reverts once the last one
  /// settles. Used by every path that lacks a single "all peripherals
  /// settled" callback — the store's per-peripheral states *are* that
  /// signal (pairing callbacks, the 60s pair watchdog, and the handoff
  /// completion arms all resolve them), which the old fixed 5s window
  /// ignored, reverting the icon while a transfer had seconds-to-a-minute
  /// left to run.
  private func beginTransferHold(_ state: TransferState) {
    transferState = state
    transferLatchedAt = Date()
    refreshStatusBarIcon()
    transferAutoEndTimer?.cancel()
    // The `$connectionStates` sink is the main settle signal; this repeating
    // check is for what the sink can't see — a transfer where no row ever
    // starts transitioning (nothing changes, so the sink never fires) and
    // the hard cap on rows that never settle.
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    timer.schedule(
      deadline: .now() + Self.transferSettleGrace, repeating: Self.transferSettleGrace)
    timer.setEventHandler { [weak self] in self?.maybeEndHeldTransfer() }
    timer.resume()
    transferAutoEndTimer = timer
  }

  /// End a held transfer once its rows have settled. No-op for explicit
  /// (`beginTransfer`) transfers — those end from their own completion.
  private func maybeEndHeldTransfer() {
    guard transferState != .idle, let latchedAt = transferLatchedAt else { return }
    let elapsed = Date().timeIntervalSince(latchedAt)
    guard elapsed >= Self.transferSettleGrace else { return }
    if bluetoothStore.isAnyPeripheralTransitioning && elapsed < Self.transferHardCap {
      return
    }
    endTransfer()
  }

  private func endTransfer() {
    transferAutoEndTimer?.cancel()
    transferAutoEndTimer = nil
    transferLatchedAt = nil
    transferState = .idle
    refreshStatusBarIcon()
  }

  /// Observes `IncomingConnection`'s transfer-direction posts so the
  /// receiving Mac's status bar reflects what's happening to it.
  private func setupTransferObservers() {
    transferReceiveObserver = NotificationCenter.default.addObserver(
      forName: .magicSwitchReceivedConnectAll, object: nil, queue: .main
    ) { [weak self] _ in
      self?.beginTransferHold(.receiving)
    }
    transferReleaseObserver = NotificationCenter.default.addObserver(
      forName: .magicSwitchReceivedUnregisterAll, object: nil, queue: .main
    ) { [weak self] _ in
      self?.beginTransferHold(.sending)
    }
    transferIncomingOneObserver = NotificationCenter.default.addObserver(
      forName: .magicSwitchPeripheralIncoming, object: nil, queue: .main
    ) { [weak self] _ in
      self?.beginTransferHold(.receiving)
    }
    transferOutgoingOneObserver = NotificationCenter.default.addObserver(
      forName: .magicSwitchPeripheralOutgoing, object: nil, queue: .main
    ) { [weak self] _ in
      self?.beginTransferHold(.sending)
    }
    // Settle signal for held transfers: any per-peripheral state flip
    // re-evaluates whether the last transitioning row just resolved.
    transferSettleObserver = bluetoothStore.$connectionStates
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.maybeEndHeldTransfer()
      }
  }

  private func statusBarTooltip() -> String {
    if !PairingStore.shared.isPaired {
      return String(localized: "Magic Switch: not paired. Open Settings → Pairing.")
    }
    switch BluetoothManager.shared.state {
    case .poweredOff:
      return String(localized: "Magic Switch: Bluetooth is off.")
    case .unauthorized:
      return String(localized: "Magic Switch: Bluetooth permission denied.")
    case .unsupported:
      return String(localized: "Magic Switch: Bluetooth not supported on this Mac.")
    case .resetting:
      return String(localized: "Magic Switch: Bluetooth is resetting.")
    case .poweredOn, .unknown:
      switch bluetoothStore.peripheralPresence {
      case .connectedHere:
        return String(localized: "Magic Switch: peripherals connected to this Mac.")
      case .away:
        return String(localized: "Magic Switch: no peripherals connected to this Mac.")
      case .none:
        return "Magic Switch"
      }
    @unknown default:
      return "Magic Switch"
    }
  }

  // MARK: - URL Commands

  /// External-control entry point: `magicswitch://switch` URLs, parsed by
  /// `SwitchURLCommand`. macOS delivers them here whether the app was already
  /// running or was just launched by the open.
  func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls {
      handleCommandURL(url)
    }
  }

  private func handleCommandURL(_ url: URL) {
    let command: SwitchURLCommand
    switch SwitchURLCommand.parse(url) {
    case .success(let parsed):
      command = parsed
    case .failure(let error):
      // The caller is a script or hotkey with no UI of its own, so a
      // notification is the only feedback channel — same for resolution
      // failures below.
      NotificationManager.showNotification(
        title: String(localized: "Invalid Switch Command"), body: error.message,
        identifier: "url-command-invalid")
      return
    }
    guard !command.selectors.isEmpty else {
      performFullSetCommand(command.direction)
      return
    }
    switch command.resolvePeripherals(in: bluetoothStore) {
    case .success(let peripherals):
      for peripheral in peripherals {
        bluetoothStore.switchPeripheral(peripheral, direction: command.direction)
      }
    case .failure(let error):
      NotificationManager.showNotification(
        title: String(localized: "Invalid Switch Command"), body: error.message,
        identifier: "url-command-invalid")
    }
  }

  /// A command with no `peripheral=` filter. `take` uses the same engine as
  /// the display trigger because it has to work while the peer is asleep (an
  /// unreachable peer isn't holding the peripherals anymore); `send` and
  /// `toggle` need the peer awake anyway, so they go through the menu's
  /// health-checked path. `onSwitch` fires once a switch is actually going to
  /// happen.
  private func performFullSetCommand(
    _ direction: SwitchDirection, onSwitch: @escaping () -> Void = {}
  ) {
    switch direction {
    case .take:
      takeAllPeripheralsIfAway(onTake: onSwitch)
    case .send, .toggle:
      // Reachability is left to the live health check in `performSwitch`,
      // not the last poll; the other refusals mirror the menu's greyed row.
      switch networkStore.switchBlocker() {
      case nil, .unreachable(_)?:
        break
      case let blocker?:
        NotificationManager.showNotification(
          title: String(localized: "Can't Switch"),
          body: blocker.userMessage,
          identifier: "url-command-no-device")
        return
      }
      guard let device = networkStore.networkDevices.first else { return }
      performSwitch(with: device, direction: direction, onSwitch: onSwitch)
    }
  }

  // MARK: - Action Handlers

  /// Runs the switch handoff with `device`. Triggered by clicking a Mac row in
  /// the menu (`toggle`) and by `performFullSetCommand`'s `send` and `toggle`
  /// (full-set `take` goes through `takeAllPeripheralsIfAway` instead — see
  /// `performFullSetCommand`). `checkHealth` confirms the peer can accept an
  /// authenticated command before we touch any local Bluetooth state.
  private func performSwitch(
    with device: NetworkDevice, direction: SwitchDirection = .toggle,
    onSwitch: @escaping () -> Void = {}
  ) {
    // Don't start a full-set switch while a per-peripheral pair/handoff is in
    // flight: it would issue a re-entrant connect/unregister on a peripheral
    // that's already transitioning. The dropdown disables the Mac row for this
    // too; this guard closes the brief click-race before the row re-renders.
    guard !bluetoothStore.isAnyPeripheralTransitioning else { return }
    bluetoothStore.isFullSetSwitchPending = true
    device.checkHealth { [weak self] result in
      // `checkHealth` can complete off-main. Hop to main before any UI or
      // store mutations, and before calling `checkActualConnectionStatusAsync`
      // (which expects to be invoked from main).
      DispatchQueue.main.async {
        guard let self = self else { return }
        switch result {
        case .success:
          self.bluetoothStore.checkActualConnectionStatusAsync { [weak self] status in
            guard let self = self else { return }
            self.bluetoothStore.isFullSetSwitchPending = false
            guard !self.bluetoothStore.isAnyPeripheralTransitioning else { return }
            self.handleSwitchAction(
              status: status, device: device, direction: direction, onSwitch: onSwitch)
          }
        case .failure(let error):
          self.bluetoothStore.isFullSetSwitchPending = false
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Switch"),
            body: error,
            identifier: "switch-preflight-failed"
          )
        case .timeout:
          self.bluetoothStore.isFullSetSwitchPending = false
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Reach Your Other Mac"),
            body: String(
              localized: "Your other Mac didn't respond. Make sure Magic Switch is running on it."),
            identifier: "switch-preflight-failed"
          )
        }
      }
    }
  }

  private func handleSwitchAction(
    status: BluetoothPeripheralStore.ConnectionStatus,
    device: NetworkDevice,
    direction: SwitchDirection,
    onSwitch: () -> Void
  ) {
    switch status {
    case .allConnected:
      // `checkHealth` already received an authenticated PING reply, so the
      // handoff can release locally without a second preflight connection.
      onSwitch()
      beginTransfer(.sending)
      performHandoffToPeer(device: device)
    case .partial where direction == .send:
      // The full-set rollback would also reconnect the peripherals the peer holds.
      let here = bluetoothStore.peripherals.filter {
        bluetoothStore.connectionState(for: $0.id) == .connected
      }
      guard !here.isEmpty else { return }
      onSwitch()
      for peripheral in here { bluetoothStore.sendPeripheralToPeer(peripheral) }
    case .allDisconnected:
      // An explicit `send` is idempotent: nothing on this Mac means nothing
      // to do — a repeated hotkey must not turn into a take.
      guard direction != .send else { return }
      onSwitch()
      takeAllPeripherals(from: device)
    case .partial:
      NotificationManager.showNotification(
        title: String(localized: "Peripherals Split Between Macs"),
        body: String(
          localized:
            "Some are on this Mac, some on your other Mac. Click a Mac in the menu to gather them all there."
        ),
        identifier: "switch-mixed-state"
      )
    }
  }

  /// Take the full registered set onto this Mac: ask `device` to release
  /// everything, then connect each peripheral locally. Shows "receiving"
  /// immediately; no preflight is needed because `executeCommand(.unregisterAll)`
  /// *is* the preflight — if it fails, nothing has changed locally yet.
  /// Shared by the menu's full-set switch and `takeAllPeripheralsIfAway`. Safe when
  /// some peripherals are already on this Mac: the peer only releases what it
  /// holds, and `connectPeripheralFromPeer` adopts an already-live connection.
  private func takeAllPeripherals(from device: NetworkDevice) {
    guard !bluetoothStore.isAnyPeripheralTransitioning else { return }
    bluetoothStore.isFullSetSwitchPending = true
    beginTransfer(.receiving)
    networkStore.executeCommand(.unregisterAll, on: device) { [weak self] result in
      // `executeCommand`'s completion fires on the outgoing-connection queue;
      // hop to main before touching the status-bar icon or the stores.
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.bluetoothStore.isFullSetSwitchPending = false
        switch result {
        case .success, .failure(.connectionFailed), .failure(.connectTimeout):
          // The transfer is nowhere near done: the peer has only *released*
          // (or vanished); the local re-pairing below is the long half.
          // Convert the explicit "receiving" into a held one so the icon
          // stays up until the last `.connecting` row settles, instead of
          // reverting here — before the first local connect even starts.
          self.beginTransferHold(.receiving)
          // Either the peer released everything (success), or we couldn't
          // reach it at all — in which case its machine is unreachable
          // (asleep, off the network, app not running) and it isn't holding
          // the peripherals anymore, since a Mac that drops off the network
          // has already released its Bluetooth devices. Both ways the
          // peripherals are free: grab them locally instead of stranding the
          // user with an error they can't act on, and arm the auto-reconnect
          // watcher as the retry safety net for any device stuck in the
          // bonded-but-not-connected state that needs a power-cycle. Mirrors
          // `takePeripheralFromPeer`'s success + unreachable arms, at full-set
          // scope.
          let eligible = self.bluetoothStore.peripherals.filter { peripheral in
            let state = self.bluetoothStore.connectionState(for: peripheral.id)
            return state != .connecting && state != .releasing
          }
          self.bluetoothStore.connectPeripherals(eligible, armForTakeover: true)
        case .failure(let err):
          self.endTransfer()
          // Reachable peer but the release-all errored, so we can't be sure
          // it let go. Don't grab outright (that could yank a peripheral from
          // a peer that didn't release); arm the HOLDS_ONE-gated watcher,
          // which reclaims each one only once the peer confirms it isn't
          // holding it — and recovers the case where the peer released but
          // the ack was lost.
          for peripheral in self.bluetoothStore.peripherals {
            self.bluetoothStore.armReconnectForTakeover(
              peripheral.id, peerMayStillBeReleasing: true)
          }
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Switch"),
            body: err.userMessage,
            identifier: "switch-disconnect-remote-failed"
          )
        }
      }
    }
  }

  /// Wire the display triggers: when a display the user marked in Settings →
  /// Other connects, or a monitor switches to this Mac's input, take the full
  /// set onto this Mac via `takeAllPeripheralsIfAway`, which works while the
  /// other Mac sleeps. A monitor switching to the other Mac's input sends.
  private func setupDisplayTrigger() {
    displayMonitor.onTriggerDisplaysConnected = { [weak self] names, onWake in
      self?.handleTriggerDisplaysConnected(names, onWake: onWake) ?? false
    }
    displayMonitor.onTriggerDisplayInputSelected = { [weak self] name, inputValue in
      self?.handleTriggerDisplayInputSelected(name, inputValue: inputValue) ?? false
    }
    displayMonitor.onTriggerDisplayInputDeselected = { [weak self] name, newInputValue in
      self?.handleTriggerDisplayInputDeselected(name, newInputValue: newInputValue) ?? false
    }
    displayMonitor.start()
  }

  /// Wire the global hotkeys (Settings → Other) to the full-set switch paths
  /// — one optional shortcut per direction, with the URL scheme's semantics:
  /// `send` and `take` are idempotent, `toggle` mirrors a menu click.
  private func setupHotkey() {
    HotkeyManager.shared.onHotkey = { [weak self] direction in
      self?.performFullSetCommand(direction)
    }
    HotkeyManager.shared.start()
  }

  /// A trigger display just connected, or this Mac woke with one marked for
  /// wake connected (runs on main). Announce it, then take the full set through the shared
  /// external-claim engine below.
  private func handleTriggerDisplaysConnected(_ names: [String], onWake: Bool) -> Bool {
    let displays = ListFormatter.localizedString(byJoining: names)
    return takeAllPeripheralsIfAway {
      NotificationManager.showNotification(
        title: onWake
          ? String(localized: "Display Connected at Wake") : String(localized: "Display Connected"),
        body: onWake
          ? String(
            localized: "Woke with \(displays) connected — switching your peripherals to this Mac.")
          : String(localized: "\(displays) connected — switching your peripherals to this Mac."),
        identifier: "display-trigger-switch"
      )
    }
  }

  /// A monitor's VCP `0x60` input switched to this Mac's configured port
  /// (runs on main).
  private func handleTriggerDisplayInputSelected(_ name: String, inputValue: Int) -> Bool {
    let inputLabel = MonitorInputService.label(for: inputValue)
    return takeAllPeripheralsIfAway {
      NotificationManager.showNotification(
        title: String(localized: "Monitor Input Switched"),
        body: String(
          localized:
            "\(name) switched to \(inputLabel) — switching your peripherals to this Mac."),
        identifier: "display-input-trigger-switch"
      )
    }
  }

  /// A monitor's VCP `0x60` input switched to the other Mac's input (runs on
  /// main). Hands peripherals to the peer if any are on this Mac. Returns
  /// `false` while `canTakeAllPeripherals` refuses or the peer is unreachable;
  /// `performFullSetCommand` reports the other refusals.
  private func handleTriggerDisplayInputDeselected(_ name: String, newInputValue: Int) -> Bool {
    guard canTakeAllPeripherals else { return false }
    guard
      bluetoothStore.peripherals.contains(where: {
        bluetoothStore.connectionState(for: $0.id) == .connected
      })
    else { return true }
    if case .unreachable? = networkStore.switchBlocker() { return false }
    let inputLabel = MonitorInputService.label(for: newInputValue)
    performFullSetCommand(.send) {
      NotificationManager.showNotification(
        title: String(localized: "Monitor Input Switched"),
        body: String(
          localized:
            "\(name) switched to \(inputLabel) — sending your peripherals to the other Mac."),
        identifier: "display-input-send-switch"
      )
    }
    return true
  }

  /// Take the full set onto this Mac in response to an automatic or external
  /// claim — the display and monitor input triggers, a full-set `take` — with the
  /// same guards as the menu switch, plus two of its own: this Mac must be
  /// awake with Bluetooth healthy — such a trigger must never ask the peer to
  /// release peripherals this Mac then can't take — and "everything already
  /// here" is a silent no-op, so a repeated trigger doesn't spam. Unlike the
  /// menu there's no clicked row to target: use the trusted peer, or fall
  /// back to a plain local grab when none is registered — the trigger is a
  /// claim on the peripherals either way. `onTake` fires once a take is
  /// actually going to happen, so the display and monitor triggers can
  /// announce themselves.
  /// Returns `false` when the guards refuse it up front.
  @discardableResult
  private func takeAllPeripheralsIfAway(onTake: @escaping () -> Void = {}) -> Bool {
    guard canTakeAllPeripherals else { return false }
    bluetoothStore.isFullSetSwitchPending = true
    bluetoothStore.checkActualConnectionStatusAsync { [weak self] status in
      guard let self = self else { return }
      self.bluetoothStore.isFullSetSwitchPending = false
      guard status != .allConnected, self.canTakeAllPeripherals else { return }
      onTake()
      // Same trusted-peer rule as the sleep handoff: registered and not
      // parked behind an identity mismatch. Reachability isn't pre-checked:
      // `takeAllPeripherals` already treats an unreachable peer as "the
      // peripherals are free — grab them locally".
      if PairingStore.shared.isPaired,
        let peer = self.networkStore.networkDevices.first(where: { $0.pendingFingerprint == nil })
      {
        self.takeAllPeripherals(from: peer)
      } else {
        // No trusted peer to ask. Connect whatever answers, and arm the
        // watcher for the rest when no other Mac is set up, so a stuck device
        // is caught the moment the user power-cycles it.
        self.bluetoothStore.connectPeripherals(
          self.bluetoothStore.peripherals,
          armForTakeover: BluetoothPeripheralStore.retriesWithoutPeer(
            self.networkStore.switchBlocker()))
      }
    }
    return true
  }

  /// `takeAllPeripheralsIfAway`'s guards, checked up front and again after
  /// its status query.
  private var canTakeAllPeripherals: Bool {
    !isSystemSleeping && !bluetoothStore.peripherals.isEmpty
      && !bluetoothStore.isAnyPeripheralTransitioning
      // The same states the status-bar icon treats as healthy (`.unknown`
      // just means CoreBluetooth hasn't reported yet, e.g. right at launch).
      && (BluetoothManager.shared.state == .poweredOn
        || BluetoothManager.shared.state == .unknown)
  }

  /// Disconnect peripherals locally then hand them to the peer. Called only
  /// after a successful preflight, but the peer can still die between the
  /// preflight and `CONNECT_ALL` — if it does, re-connect peripherals
  /// locally rather than leave them stranded.
  private func performHandoffToPeer(device: NetworkDevice) {
    // Paint every row "Sending…" before the releases start — the mirror of
    // the peer's "Pairing…", and what keeps `isAnyPeripheralTransitioning`
    // true for the whole release window now that the IOBluetooth work runs
    // asynchronously on the store's Bluetooth queue. Without it, a second
    // hotkey/trigger/click during the releases would pass the re-entrancy
    // guards and launch a take against the in-flight handoff. The release
    // path leaves `.releasing` rows alone, so the paint survives until a
    // terminal branch below resolves it.
    bluetoothStore.beginFullSetRelease()
    let releases = DispatchGroup()
    for peripheral in bluetoothStore.peripherals {
      releases.enter()
      bluetoothStore.unregisterFromPC(peripheral) { _ in releases.leave() }
    }
    releases.notify(queue: .main) { [weak self] in
      self?.continueHandoffToPeer(device: device)
    }
  }

  /// Rest of the full-set handoff, entered once every local release landed.
  private func continueHandoffToPeer(device: NetworkDevice) {
    let ids = bluetoothStore.peripherals.map(\.id)
    bluetoothStore.waitForLocalDisconnect(of: ids) { [weak self] allDisconnected in
      guard let self = self else { return }
      guard allDisconnected else {
        self.bluetoothStore.rollBackFullSetRelease()
        self.endTransfer()
        NotificationManager.showNotification(
          title: String(localized: "Couldn't Switch"),
          body: String(localized: "Couldn't disconnect the peripherals from this Mac."),
          identifier: "switch-disconnect-local-failed"
        )
        return
      }
      let sentAt = Date()
      self.networkStore.executeCommand(.connectAll, on: device) { [weak self] result in
        // The completion fires on the outgoing-connection queue (see
        // `takeAllPeripherals`); hop to main before `endTransfer` touches
        // the status-bar button and the transfer/latch state the settle
        // observer reads on main.
        DispatchQueue.main.async {
          guard let self = self else { return }
          if case .failure(let err) = result {
            if err.reachedPeer {
              self.bluetoothStore.rollBackFullSetRelease(
                from: device, sentAt: sentAt, peerReplied: err.peerReplied)
            } else {
              // `connectPeripheral` flips each row to `.connecting`, which
              // clears the "Sending…" state on its own.
              self.bluetoothStore.rollBackFullSetRelease()
            }
            self.endTransfer()
            NotificationManager.showNotification(
              title: String(localized: "Couldn't Switch"),
              body: err.reachedPeer
                ? String(
                  localized:
                    "\(err.userMessage) Reconnecting to this Mac any peripherals your other Mac didn't take.",
                  comment: "%@ is a whole sentence saying why the switch failed")
                : String(
                  localized: "\(err.userMessage) Reconnecting your peripherals to this Mac.",
                  comment: "%@ is a whole sentence saying why the switch failed"),
              identifier: "switch-connect-failed"
            )
          } else {
            self.bluetoothStore.finishFullSetRelease()
            self.endTransfer()
          }
        }
      }
    }
  }

  // MARK: - Settings Management

  /// Observes `.magicSwitchReceivedPing` (posted by `IncomingConnection`
  /// when this Mac handles a `.notification` command) and flashes the
  /// status-bar icon. This is the fallback signal for the case where
  /// `UNUserNotificationCenter` silently drops the alert — which it does
  /// reliably on ad-hoc-signed sandboxed builds where notification
  /// authorization can't be granted.
  private func setupPingFlashObserver() {
    pingObserver = NotificationCenter.default.addObserver(
      forName: .magicSwitchReceivedPing,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.flashStatusBarIcon()
    }
  }

  /// Briefly swap the status-bar icon to a "bell" symbol, then restore
  /// the real state via `refreshStatusBarIcon()`. A transfer or
  /// needs-attention refresh during the flash window cuts it short —
  /// that's fine, the state change is more important to surface — but
  /// idle refreshes (connection-state churn) leave it up for the full 3s.
  private func flashStatusBarIcon() {
    guard let button = statusItem?.button else { return }
    // A transfer arrow outranks the bell: mid-transfer the user is watching
    // the icon for exactly that state, and the 3s flash would blank it out.
    guard transferState == .idle else { return }
    let description = String(localized: "Received a ping from the other Mac")
    let flash = NSImage(systemSymbolName: "bell.badge.fill", accessibilityDescription: description)
    flash?.isTemplate = true
    button.image = flash
    button.toolTip = description
    button.setAccessibilityLabel(description)
    pingFlashTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    timer.schedule(deadline: .now() + 3.0)
    timer.setEventHandler { [weak self] in
      self?.pingFlashTimer = nil
      self?.refreshStatusBarIcon()
    }
    timer.resume()
    pingFlashTimer = timer
  }

  /// Opens the Settings window. We deliberately don't route through the
  /// SwiftUI `Settings { ... }` scene + `sendAction(showSettingsWindow:)`
  /// here — that path produces a Dock icon and an active app but no
  /// visible window on this codebase (LSUIElement + `.accessory` default),
  /// likely because the scene isn't fully wired up when invoked from a
  /// status-menu action handler. We host `SettingsView` in a plain
  /// `NSWindow` instead. Tooltips (`.help(...)`) need the window to be
  /// properly key under `.regular` to fire — hence the policy bump +
  /// `makeKeyAndOrderFront(_:)`.
  @objc func openSettingsWindow(_ sender: Any?) {
    PairingStore.shared.refreshState()
    NSApp.setActivationPolicy(.regular)
    if settingsWindowController == nil {
      settingsWindowController = makeSettingsWindowController()
    }
    settingsHostingView?.rootView = SettingsWindowContent(isOpen: true)
    settingsWindowController?.showWindow(nil)
    settingsWindowController?.window?.makeKeyAndOrderFront(nil)
    // Activate AFTER ordering the window front so macOS switches to the Space
    // the window lives on (activating before a window exists can strand the
    // user on a full-screen Space). Deliberately the deprecated
    // `ignoringOtherApps:` form — the cooperative `activate()` won't take over
    // another app's full-screen Space.
    NSApp.activate(ignoringOtherApps: true)
  }

  private func makeSettingsWindowController() -> NSWindowController {
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: NSSize(width: 600, height: 400)),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    window.center()
    window.title = String(localized: "Settings")
    // Keep the window object around after the user closes it so re-opening
    // reuses it rather than building a new one.
    window.isReleasedWhenClosed = false
    let hostingView = NSHostingView(rootView: SettingsWindowContent(isOpen: true))
    window.contentView = hostingView
    window.delegate = self
    settingsHostingView = hostingView
    return NSWindowController(window: window)
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
      window === settingsWindowController?.window
    else { return }
    settingsHostingView?.rootView = SettingsWindowContent(isOpen: false)
  }

  /// Clicking the update banner shows the update — the same action as the
  /// Update Available rows it points at — and clicking the updated banner opens
  /// that version's release notes. Every other Magic Switch notification is
  /// informational and just dismisses.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    #if !APP_STORE
      if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
        switch response.notification.request.identifier {
        case UpdateChecker.updateNotificationIdentifier:
          DispatchQueue.main.async { UpdateChecker.shared.checkForUpdates() }
        case UpdateChecker.updateInstalledNotificationIdentifier:
          if let url = UpdateChecker.shared.installedReleaseNotesURL {
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
          }
        default:
          break
        }
      }
    #endif
    completionHandler()
  }

  /// Gives the app a Dock icon while a normal window is open (Settings or
  /// Sparkle's update windows) and drops it once the last one closes.
  private func setupActivationPolicyTracking() {
    let center = NotificationCenter.default
    windowCloseObserver = center.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      // Only react when a normal-level window closes. The status-item
      // NSMenu fires willClose as soon as the user picks Settings —
      // reacting to that races against the Settings window actually
      // appearing (we'd flip back to .accessory before SwiftUI has put
      // the window on screen, killing the open). Status-item windows
      // and popovers live at non-`.normal` levels and would hit the
      // same race.
      guard let window = notification.object as? NSWindow, window.level == .normal else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.dockIconGrace) {
        self?.dropDockIconIfNoWindow()
      }
    }
    windowShownObservers = [
      NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification,
    ].map { name in
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
        guard let window = notification.object as? NSWindow, window.level == .normal else { return }
        self?.showDockIconIfWindowOpen()
      }
    }
  }

  private var hasOpenWindow: Bool {
    NSApp.windows.contains { $0.level == .normal && ($0.isVisible || $0.isMiniaturized) }
  }

  private func showDockIconIfWindowOpen() {
    if hasOpenWindow, NSApp.activationPolicy() == .accessory {
      NSApp.setActivationPolicy(.regular)
    }
  }

  private func dropDockIconIfNoWindow() {
    if !hasOpenWindow {
      NSApp.setActivationPolicy(.accessory)
    }
  }
}

/// `SettingsView` while its window is open. Closing the window doesn't make
/// SwiftUI run the tabs' `onDisappear` or stop their updates; emptying it does.
private struct SettingsWindowContent: View {
  let isOpen: Bool

  var body: some View {
    if isOpen {
      SettingsView()
    } else {
      Color.clear
    }
  }
}

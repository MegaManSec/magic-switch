import Foundation
import IOBluetooth
import IOKit.ps
import SwiftUI

/// Protocol defining the interface for Bluetooth peripheral management operations
protocol BluetoothPeripheralManageable {
  /// Fetches and updates the list of connected peripherals
  func fetchConnectedPeripherals()

  /// Adds a new peripheral to the managed list
  func addPeripheral(_ peripheral: BluetoothPeripheral)

  /// Initiates connection to a peripheral
  func connectPeripheral(_ peripheral: BluetoothPeripheral)

  /// Initiates takeover from the peer Mac, re-pairing only if the bonded connect is refused
  func connectPeripheralFromPeer(_ peripheral: BluetoothPeripheral)

  /// Disconnects from a peripheral
  func disconnectPeripheral(_ peripheral: BluetoothPeripheral)
}

/// Manages the state and operations of Bluetooth peripherals
final class BluetoothPeripheralStore: NSObject, ObservableObject, BluetoothPeripheralManageable {
  // MARK: - Singleton

  static let shared = BluetoothPeripheralStore()

  /// Upper bound on one peripheral's connect attempt; a peer's handoff wait
  /// is derived from it.
  static let connectDeadline = Constants.pairTimeout

  // MARK: - Constants

  private enum Constants {
    static let queueLabel = "com.magicswitch.bluetooth"
    /// Deadline for one peripheral's whole connect attempt: preflight, time
    /// queued behind other pairings, the pairing, and the connection after
    /// it. A stuck pairing is caught sooner by `pairStallTimeout`.
    static let pairTimeout: TimeInterval = 60
    /// How long a running pairing may go without a progress callback before
    /// it's abandoned. `IOBluetoothDevicePair.start()` has no timeout of its
    /// own.
    static let pairStallTimeout: TimeInterval = 20
    /// The stall limit once the device asks for a PIN; above `bluetoothd`'s
    /// own limit of about 30s.
    static let pinEntryStallTimeout: TimeInterval = 35
    /// How long to let `-remove` settle in the Bluetooth daemon before pairing
    /// again. Re-pairing inside this window races the unbond and fails.
    static let unbondSettle: TimeInterval = 0.5
    /// Gap between one pairing finishing and the next one starting.
    static let pairSettle: TimeInterval = 1
    /// Window in which system connect notifications share one snapshot.
    static let connectSnapshotCoalesce: TimeInterval = 0.5
    /// The PIN that older peripherals without keys have built in.
    static let fixedPINCode = "0000"
    /// How long `waitForLocalDisconnect` waits for a released device to
    /// disconnect. Must stay under `intentionalReleaseGrace` and the peer's
    /// `releaseBodyTimeout`, less the time `-remove` itself takes.
    static let releaseDisconnectTimeout: TimeInterval = 15
    /// How long after wake to wait before deciding whether the peer holds a
    /// peripheral we released for sleep. Gives Wi-Fi time to reassociate so a
    /// peer that's actively using the peripheral doesn't look unreachable and
    /// get it yanked back.
    static let wakeReclaimDelay: TimeInterval = 5
    /// Upper bound on how long `prepareForSleep` blocks the (held) sleep
    /// transition waiting for the peer to ack the proactive handoff push (see
    /// `prepareForSleep`). A present peer acks in well under a second; the cap
    /// keeps a peer that vanished in the same instant from delaying sleep more
    /// than briefly. Stays well inside the OS's ~30s power-handler watchdog.
    static let sleepHandoffAckTimeout: TimeInterval = 3
    /// How long a shutdown waits for the peer to answer a ping before it
    /// keeps the peripherals paired here instead of handing them off.
    static let shutdownPingTimeout: TimeInterval = 3
    /// How often the auto-reconnect watcher pages a dropped peripheral to see
    /// whether it's back (`answersPage`); only one that answers gets a connect
    /// attempt. A short, *constant* cadence is deliberate: the watcher exists
    /// to grab a peripheral soon after the user power-cycles a stuck device,
    /// and that reconnect only succeeds within a brief window.
    static let reconnectProbeInterval: TimeInterval = 5
    /// Page timeout for `answersPage`, in 0.625ms baseband slots: 2.56s, two
    /// R1 page-scan intervals, so either page train reaches a connectable
    /// device. Well under the 6.25s default because the page blocks
    /// `bluetoothQueue`, which also answers the peer's `HOLDS_ONE`.
    static let presencePageTimeout: BluetoothHCIPageTimeout = 0x1000
    /// Timer leeway for the probe — kept small so the OS can coalesce the
    /// wakeup a little without materially delaying the catch.
    static let reconnectProbeLeeway: DispatchTimeInterval = .milliseconds(500)
    /// Upper bound on how long the watcher keeps trying to reclaim one
    /// peripheral before giving up. The recovery case is a user who notices a
    /// stuck peripheral and power-cycles it, so a few minutes covers it; an
    /// hour would just burn wakeups on a device that's genuinely gone (off, out
    /// of range, carried away). A fresh drop or wake re-arms it.
    static let reconnectMaxWindow: TimeInterval = 600
    /// How long after a deliberate release (handoff / sleep) the
    /// matching IOBluetooth disconnect is expected to arrive. A disconnect
    /// seen within this window is treated as that release and doesn't re-arm
    /// the watcher; a disconnect seen later is treated as a genuine drop. This
    /// stops a release whose disconnect notification never arrived from
    /// leaving a stale flag that suppresses a real reconnect.
    static let intentionalReleaseGrace: TimeInterval = 60
    /// For a peripheral that keeps its pairing, how long after a release this
    /// Mac keeps re-closing a macOS auto-reconnect of the kept bond so the peer
    /// can take.
    static let handoffReleaseLease: TimeInterval = 30
    /// How long after a take's release fails, or a send from the peer arrives,
    /// the watcher (or, with auto-reconnect off, `pollPeerRelease`) reads the
    /// peer's "holding" as a release still finishing. `intentionalReleaseGrace` must cover this plus
    /// `releaseDisconnectTimeout`.
    static let peerReleaseGrace: TimeInterval = 30
    /// Consecutive peer-absent `HOLDS_ONE` probes an *adoption* needs before
    /// it takes a peripheral. Two probes (one extra tick) give Wi-Fi that's
    /// still reassociating after wake a chance to come up — so a peer that's
    /// actually alive gets to answer and stand the adoption down — while
    /// keeping lid-open → peripheral-back under ~20s.
    static let adoptionRequiredAbsentStreak = 2
    /// Failed local pair attempts after which an adoption gives up. A free
    /// peripheral pairs on the first try; repeated failures usually mean it's
    /// still held by a peer we can't reach over the network (pairing a held
    /// Magic device just hangs), so bound the phantom "Pairing…" churn.
    /// Reclaims — a prior claim — keep the full `reconnectMaxWindow` retry.
    static let adoptionMaxPairAttempts = 3
  }

  // MARK: - Dependencies

  private let bluetoothQueue = DispatchQueue(label: Constants.queueLabel, qos: .userInitiated)

  /// Releases held peripherals just before this Mac sleeps. A sleeping Mac
  /// can't be asked to release over the network, so we hand them off *before*
  /// becoming unreachable.
  private let sleepMonitor = SleepMonitor()

  // MARK: - Properties

  /// `@AppStorage` key for the "release peripherals when this Mac sleeps"
  /// preference. Referenced by the Other settings tab's toggle too, so it
  /// lives here as the single source of truth for the key string.
  static let releaseOnSleepDefaultsKey = "releaseHeldPeripheralsOnSleep"

  /// `@AppStorage` key for the "keep trying to reconnect dropped peripherals"
  /// preference. Also bound by the Other settings tab, so the key string
  /// lives here as the single source of truth.
  static let autoReconnectDefaultsKey = "autoReconnectDroppedPeripherals"

  /// `@AppStorage` key for showing the per-peripheral "switch without
  /// unpairing" choice on the Peripherals tab. Off (default), every handoff
  /// unbinds (`-remove`); see `keepsPairing`.
  static let choosesKeptPairingsDefaultsKey = "choosePeripheralsKeepingPairings"

  private static let keptPairingAddressesDefaultsKey = "peripheralsKeepingPairings"
  private static let legacyKeepPairingsOnSwitchDefaultsKey = "keepPairingsOnSwitch"

  /// The code a keyboard using the older PIN pairing is given; the user types
  /// it on the keyboard, then presses Return.
  static let typedPairingCode = "0"

  /// `@AppStorage` key for the per-peripheral icon/type overrides map.
  static let typeOverridesDefaultsKey = "peripheralTypeOverrides"

  /// `@AppStorage` key for the last-known Class of Device per address.
  static let deviceClassesDefaultsKey = "peripheralDeviceClasses"

  /// `@AppStorage` key for the addresses that have asked for a PIN.
  static let pinPairingAddressesDefaultsKey = "peripheralsPairingWithPIN"

  @AppStorage("peripherals") private var peripheralsData: Data = Data()

  @AppStorage(BluetoothPeripheralStore.typeOverridesDefaultsKey)
  private var typeOverridesData: Data = Data()

  @AppStorage(BluetoothPeripheralStore.deviceClassesDefaultsKey)
  private var deviceClassesData: Data = Data()

  @AppStorage(BluetoothPeripheralStore.pinPairingAddressesDefaultsKey)
  private var pinPairingAddressesData: Data = Data()

  /// When set (default), `prepareForSleep` releases held peripherals on
  /// system sleep. Off lets a user keep a peripheral bonded to a Mac that
  /// sleeps (the watcher still reclaims it on wake if it doesn't reconnect).
  @AppStorage(BluetoothPeripheralStore.releaseOnSleepDefaultsKey)
  private var releaseOnSleep: Bool = true

  /// When set (default), a peripheral that drops while it should be on this
  /// Mac is retried by the auto-reconnect watcher until it's back in range
  /// and the peer isn't using it, or the `reconnectMaxWindow` expires. Off
  /// disables the watcher entirely. Read at use-time (no observation needed):
  /// `armReconnect` refuses when off and `reconnectTick` tears itself down.
  @AppStorage(BluetoothPeripheralStore.autoReconnectDefaultsKey)
  private var autoReconnect: Bool = true

  @Published private(set) var peripherals: [BluetoothPeripheral] = [] {
    didSet {
      savePeripherals()
    }
  }

  @Published private(set) var discoveredPeripherals: [BluetoothPeripheral] = []

  /// User-chosen type per peripheral address, overriding auto-detection. Local
  /// to this Mac (not synced — the peer auto-detects its own icons). Persisted.
  @Published private(set) var typeOverrides: [String: PeripheralType] = [:] {
    didSet { saveTypeOverrides() }
  }

  /// Bluetooth Class of Device per address, captured from the live paired
  /// snapshot. Feeds auto-detection (especially audio gear, whose names rarely
  /// say "headphones"). Persisted, and merged rather than replaced on each
  /// `fetchConnectedPeripherals`: a handed-off peripheral leaves the local
  /// paired list, and dropping its class would flip type-based matching (menu
  /// icons, URL-scheme type selectors) to name-only exactly when a cross-Mac
  /// `take` needs it. A device's class never changes for a given address, so
  /// kept entries stay correct.
  @Published private(set) var deviceClasses: [String: UInt32] = [:] {
    didSet { saveDeviceClasses() }
  }

  /// Registered peripherals that have asked this Mac for a PIN while pairing,
  /// i.e. that use the older PIN pairing. Persisted; see `needsTypedCode`.
  @Published private(set) var pinPairingAddresses: Set<String> = [] {
    didSet { savePINPairingAddresses() }
  }

  /// Registered peripherals the user chose to switch without unpairing.
  /// Persisted; see `keepsPairing`.
  @Published private(set) var keptPairingAddresses: Set<String> = [] {
    didSet {
      UserDefaults.standard.set(
        keptPairingAddresses.sorted(), forKey: Self.keptPairingAddressesDefaultsKey)
    }
  }

  /// Runtime connection state per peripheral id. Driven by pair completion and
  /// IOBluetooth disconnect notifications.
  @Published private(set) var connectionStates: [String: PeripheralConnectionState] = [:]

  /// Battery percentage per connected peripheral id, refreshed by each
  /// `fetchConnectedPeripherals` snapshot (the Peripherals tab polls that on
  /// a 2s timer). Published state rather than a read-at-render registry
  /// lookup because a just-connected device surfaces `BatteryPercent` a
  /// beat *after* its `.connected` state change — a view that reads the
  /// registry directly during that render never hears about the late value.
  @Published private(set) var batteryLevels: [String: Int] = [:]

  /// One-shot waiters for handoff connect results, so an incoming network
  /// command that waits for the outcome (see `acceptHandoff`) can acknowledge
  /// "connected" instead of merely "connect attempt started".
  private var connectResultWaiters: [String: [(Bool) -> Void]] = [:]

  /// Inline per-peripheral error shown under the row in the menu-bar dropdown
  /// (so a failed switch is visible without relying on the system notification).
  /// Set on a switch failure; fades after 5s, or sooner when `setConnectionState`
  /// sees the next attempt (`.connecting`) or success (`.connected`).
  @Published private(set) var peripheralOperationError: [String: String] = [:]

  /// Peripherals the watcher is still bringing back on a prior claim after a
  /// failed attempt or a drop. Main-only.
  @Published private(set) var awaitingReconnect: Set<String> = []

  /// Peripherals whose connect attempt failed, or that dropped off this Mac,
  /// since the watcher took them on; see `awaitingReconnect`. Main-only.
  private var reconnectNeedsUser: Set<String> = []

  private var isBluetoothOn: Bool {
    IOBluetoothHostController.default().powerState != kBluetoothHCIPowerStateOFF
  }

  /// Per-peripheral fade timers for `peripheralOperationError`.
  private var peripheralErrorTimers: [String: DispatchSourceTimer] = [:]

  /// In-flight `IOBluetoothDevicePair` instances, kept alive until
  /// `devicePairingFinished` fires. Without this, ARC frees the pair mid-op and
  /// macOS aborts pairing, dropping the peripheral seconds after it connects.
  private var pendingPairs: [String: IOBluetoothDevicePair] = [:] {
    didSet {
      guard pendingPairs.isEmpty, !oldValue.isEmpty else { return }
      pairStallTimer?.cancel()
      pairStallTimer = nil
      pairSettling = true
      DispatchQueue.main.asyncAfter(deadline: .now() + Constants.pairSettle) { [weak self] in
        guard let self = self else { return }
        self.pairSettling = false
        self.admitNextQueuedPair()
      }
    }
  }

  /// Pairs waiting for the one in `pendingPairs` to finish and settle. Only
  /// one pairing may run at a time: overlapping pairs share the classic
  /// session, and the later one's confirmation surfaces as the macOS
  /// Connection Request dialog. Main-only.
  private var queuedPairs: [PairRequest] = []

  /// True for `Constants.pairSettle` after the last pending pair finishes;
  /// admissions queue meanwhile. Main-only.
  private var pairSettling = false

  /// Stall limit for the running pairing (pairings run one at a time).
  /// Main-only.
  private var pairStallTimer: DispatchSourceTimer?

  /// Addresses whose current pair is waiting for the code to be typed on the
  /// keyboard, with `PairingCodePanel` showing it. Main-only.
  private var codeRequests: Set<String> = []

  private struct PairRequest {
    let peripheral: BluetoothPeripheral
    let device: IOBluetoothDevice
    let attempt: UInt64
  }

  /// The attempt token each pending pair was created under, maintained in
  /// lockstep with `pendingPairs`. The delegate must fail with the *pair's
  /// own* token — reading the address's current token at callback time would
  /// let a stale pair inherit a newer attempt's token during the window
  /// where that attempt has minted but not yet installed its pair. Main-only.
  private var pendingPairAttempts: [String: UInt64] = [:]

  /// Addresses whose local bond an escalation removed and which haven't
  /// reached `.connected` since. A failure while an address is in here means
  /// the pairing was torn down and not restored — the one outcome no retry
  /// cadence can undo for the user, so it's reported even on the paths that
  /// otherwise stay silent. Main-only.
  private var bondsAwaitingRepair: Set<String> = []

  /// Disconnect notification observers, keyed by peripheral id.
  private var disconnectObservers: [String: IOBluetoothUserNotification] = [:]

  /// Watchdog timers for in-flight pair attempts, keyed by peripheral id.
  /// If the pair callback hasn't fired by `Constants.pairTimeout`, the
  /// timer flips the peripheral back to `.disconnected` so the UI unsticks.
  private var pairTimers: [String: DispatchSourceTimer] = [:]

  /// MAC addresses we unpaired in `prepareForSleep` on the last sleep (the
  /// release-on-sleep subset). On wake, when auto-reconnect is off, we do the
  /// original one-shot reclaim for just these. The process stays alive across
  /// sleep, so an in-memory set is enough.
  private var peripheralsReleasedForSleep: Set<String> = []

  /// MAC addresses that were *connected to this Mac* immediately before the
  /// last sleep — a superset of `peripheralsReleasedForSleep` that also
  /// includes peripherals we left bonded because there was no peer to hand
  /// them to. On wake the watcher tries to reclaim any that didn't come back
  /// on their own, so "whatever I was using before I closed the lid" returns
  /// even when nothing was handed off. Only consulted when auto-reconnect is
  /// on.
  private var connectedBeforeSleep: Set<String> = []

  /// Global IOBluetooth connect observer. Fires for *any* device the OS
  /// pairs/connects, including ones the user connects via the system
  /// Bluetooth menu (not via Magic Switch). Used to keep the Peripherals tab
  /// live without polling.
  private var globalConnectObserver: IOBluetoothUserNotification?

  /// See `snapshotAfterSystemConnect`. Main-only.
  private var connectSnapshotHeld = false
  private var connectSnapshotPending = false

  /// Peripherals the auto-reconnect watcher is trying to get onto this Mac,
  /// keyed by id, with the time each was armed (for the `reconnectMaxWindow`
  /// bound). An entry comes in one of two flavours: a *reclaim* (default —
  /// this Mac has a prior claim: a genuine drop, a failed handoff, or a held
  /// set being chased back after wake) or an *adoption* (no prior claim; see
  /// `adoptionProgress`). Main-only.
  private var reconnectWatchlist: [String: Date] = [:]

  /// Ids with a probe/reclaim chain in flight, so overlapping ticks don't
  /// fire a second `HOLDS_ONE` or pair attempt for the same peripheral while
  /// the first is still resolving. Main-only.
  private var reconnectInFlight: Set<String> = []

  /// Set while a `probeAndReclaim` pass is still paging; a tick doesn't start
  /// another until it ends. Main-only.
  private var isProbingPresence = false

  /// Ids the user asked to take (menu, Settings, hotkey, URL), or the peer
  /// sent here, that the watcher is still chasing; giving up on one of these is reported, giving
  /// up on a routine drop or adoption is not. Main-only.
  private var takeArmed: Set<String> = []

  /// Per id, when `Constants.peerReleaseGrace` ends; see `armTakeReconnect`.
  /// Doubles as `pollPeerRelease`'s token. Main-only.
  private var peerReleaseDeadlines: [String: Date] = [:]

  /// Per-id bookkeeping for adoption arms; see `adoptionProgress`.
  private struct AdoptionProgress {
    /// Consecutive `HOLDS_ONE` probes that ended peer-absent (unreachable at
    /// the TCP/connect layer). Reset implicitly: any answered probe stands
    /// the adoption down instead.
    var peerAbsentStreak = 0
    /// Local pair attempts made for this adoption so far.
    var pairAttempts = 0
  }

  /// Watchlist entries armed as *adoption*: peripherals this Mac wasn't
  /// holding (they lived on the peer) whose peer has dropped off the network
  /// — slept, shut down, or left. Presence in this map is what distinguishes
  /// an adoption from a reclaim. Adoption is deliberately more polite: it
  /// takes a peripheral only from a *provably absent* peer (per
  /// `continueAdoption`), stands down the moment a live peer answers at all
  /// — "not holding" included, so a prior holder's reclaim or the user
  /// outranks it — and caps its pair attempts. Main-only.
  private var adoptionProgress: [String: AdoptionProgress] = [:]

  /// Ids we released on purpose (handoff, Send, sleep), each with
  /// the time it was flagged. The disconnect notification that follows within
  /// `Constants.intentionalReleaseGrace` must not arm the watcher — the
  /// peripheral is meant to leave this Mac. A *later* disconnect is treated as
  /// a genuine drop, so a release whose notification never arrived can't leave
  /// a stale flag that suppresses a real reconnect. Consumed by
  /// `handlePeripheralDisconnected`. Main-only.
  private var intentionalReleases: [String: Date] = [:]

  /// Per-device release windows (expiry), only for peripherals that keep their pairing:
  /// while active, a macOS reconnect of the kept bond here is re-closed and the
  /// device isn't adopted, so the peer can take it. Main-only.
  private var releaseLeases: [String: Date] = [:]
  private var releaseLeaseTimers: [String: DispatchSourceTimer] = [:]

  /// Self-rescheduling one-shot probe timer; runs only while
  /// `reconnectWatchlist` is non-empty, at `Constants.reconnectProbeInterval`.
  private var reconnectTimer: DispatchSourceTimer?

  /// When this Mac last started to sleep and last woke; see `wasAsleep(at:)`.
  /// Main-only.
  private var lastSleepStart = Date.distantPast
  private var lastWake = Date.distantPast

  /// Per-address flag: should a pair-watchdog timeout surface a user
  /// notification? True for interactive connects, false for watcher retries
  /// (which would otherwise spam "Pairing Timed Out" while a device is stuck).
  private var pairTimeoutShouldAnnounce: [String: Bool] = [:]

  /// Identity of the newest connect attempt per address. Everything above is
  /// keyed by address alone, and overlapping attempts for one address are
  /// reachable (a silent watcher retry can still be in flight — up to the
  /// 60s pair watchdog — when a peer command starts a fresh attempt). Failure
  /// paths carry their attempt's token and no-op once it's stale, so the old
  /// attempt's late death can't cancel the new attempt's watchdog, consume
  /// its announce flag, or fail its waiters. Guarded by `attemptTokenLock`
  /// (not main-only) so the Bluetooth queue's preflight can re-check it
  /// mid-attempt — a cancel must be able to stop a blocked attempt's
  /// destructive steps before they run.
  private var connectAttemptTokens: [String: UInt64] = [:]
  /// Backing counter for `connectAttemptTokens`, under the same lock.
  private var connectAttemptCounter: UInt64 = 0
  private let attemptTokenLock = NSLock()

  /// Ids whose take has the peer release round trip still in flight. A
  /// cancel inside that window is refused: the UNREGISTER can't be un-sent,
  /// and abandoning its success would strand the peripheral — released by
  /// the peer, claimed by no one, with the watcher already stood down.
  /// Main-only.
  /// Counted, not a flag: overlapping takes of one peripheral each own a
  /// release, and the first to finish must not clear the guard for the rest.
  @Published private(set) var takeReleasesInFlight: [String: Int] = [:]

  /// Reserves the set while a full-set switch awaits preflight or peer release,
  /// before individual peripherals enter a transition. Main-only.
  @Published var isFullSetSwitchPending = false {
    didSet {
      guard !isFullSetSwitchPending, !deferredWakeReclaim.isEmpty else { return }
      // Async, so the switch that just cleared the flag acts first.
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        let released = self.deferredWakeReclaim
        self.deferredWakeReclaim = []
        self.directReclaimAfterWake(released)
      }
    }
  }

  /// Sleep-released ids whose `directReclaimAfterWake` landed while a
  /// full-set switch was pending; rerun once the flag clears. Main-only.
  private var deferredWakeReclaim: Set<String> = []

  // MARK: - Computed Properties

  var availablePeripherals: [BluetoothPeripheral] {
    discoveredPeripherals.filter { discovered in
      !peripherals.contains(where: { $0.id == discovered.id })
    }
  }

  func connectionState(for peripheralID: String) -> PeripheralConnectionState {
    connectionStates[peripheralID] ?? .disconnected
  }

  /// True while a full-set request is pending or any registered peripheral is
  /// mid-transition (`.connecting` or `.releasing`). Switching is blocked so it can't
  /// issue a re-entrant connect/release on a peripheral that's already pairing
  /// or being handed off. Reads `connectionStates`; main-thread only.
  var isAnyPeripheralTransitioning: Bool {
    isFullSetSwitchPending
      || peripherals.contains { peripheral in
        let state = connectionState(for: peripheral.id)
        return state == .connecting || state == .releasing
      }
  }

  enum PeripheralPresence {
    case none
    case connectedHere
    case away
  }

  /// Whether any registered peripheral is on this Mac, none are, or the
  /// answer isn't known. `.releasing` counts as here: the device stays
  /// physically connected through the handoff preflight, and the transfer
  /// arrow takes over the icon once the release actually starts. Reads
  /// `connectionStates`; main-thread only.
  var peripheralPresence: PeripheralPresence {
    Self.presence(of: peripherals, connectionStates: connectionStates)
  }

  /// A registered peripheral with no `connectionStates` entry hasn't been
  /// resolved by a snapshot yet (every snapshot writes one per registered
  /// id), so its absence means "unknown", not "away".
  static func presence(
    of peripherals: [BluetoothPeripheral],
    connectionStates: [String: PeripheralConnectionState]
  ) -> PeripheralPresence {
    guard !peripherals.isEmpty else { return .none }
    var unresolved = false
    for peripheral in peripherals {
      switch connectionStates[peripheral.id] {
      case .connected, .releasing: return .connectedHere
      case .disconnected, .connecting: break
      case nil: unresolved = true
      }
    }
    return unresolved ? .none : .away
  }

  /// Resolved display type for `peripheral`: the user's manual override if set,
  /// otherwise auto-detected from the name and (when known) its Class of Device.
  func peripheralType(for peripheral: BluetoothPeripheral) -> PeripheralType {
    if let override = typeOverrides[peripheral.id] { return override }
    return PeripheralType.detect(name: peripheral.name, classOfDevice: deviceClasses[peripheral.id])
  }

  /// Set (or, with `nil`, clear → back to automatic) the icon/type override for
  /// a peripheral address. Persisted immediately via the `typeOverrides` didSet.
  func setTypeOverride(_ type: PeripheralType?, for id: String) {
    let apply: () -> Void = { [weak self] in
      guard let self = self else { return }
      if let type {
        self.typeOverrides[id] = type
      } else {
        self.typeOverrides.removeValue(forKey: id)
      }
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  /// Choose whether a handoff of the registered peripheral `id` keeps its
  /// pairing. Main-thread (Settings UI) only.
  func setKeepsPairing(_ enabled: Bool, for id: String) {
    if enabled {
      guard peripherals.contains(where: { $0.id == id }) else { return }
      keptPairingAddresses.insert(id)
    } else {
      keptPairingAddresses.remove(id)
    }
  }

  /// Whether a handoff of `id` closes its connection and keeps the pairing on
  /// both Macs instead of unbinding it. Reads `UserDefaults`, so any queue.
  private func keepsPairing(_ id: String) -> Bool {
    let defaults = UserDefaults.standard
    return defaults.bool(forKey: Self.choosesKeptPairingsDefaultsKey)
      && defaults.stringArray(forKey: Self.keptPairingAddressesDefaultsKey)?.contains(id) == true
  }

  // MARK: - Initialization

  private override init() {
    super.init()
    loadPeripherals()
    loadTypeOverrides()
    loadDeviceClasses()
    loadPINPairingAddresses()
    loadKeptPairingAddresses()
    registerForSystemBluetoothConnects()
    fetchConnectedPeripherals()
    setupSleepRelease()
  }

  /// Wire the sleep/wake hooks: snapshot (and, when configured, release) held
  /// peripherals just before sleep, and reclaim them on wake.
  private func setupSleepRelease() {
    sleepMonitor.onWillSleep = { [weak self] in
      self?.prepareForSleep()
    }
    sleepMonitor.onDidWake = { [weak self] in
      self?.reclaimPeripheralsAfterWake()
    }
    sleepMonitor.start()
  }

  /// Runs (on main) from `SleepMonitor` immediately before sleep, with the
  /// power transition held until it returns. Two jobs:
  ///
  /// 1. Snapshot the registered peripherals currently connected to this Mac
  ///    into `connectedBeforeSleep`, so `reclaimPeripheralsAfterWake` can try
  ///    to get *whatever we were using* back on wake — not just the subset we
  ///    actively handed off. This is what recovers a device that drops on a
  ///    lid-close with no peer to hand it to and then won't reconnect (the
  ///    macOS-side bug the watcher exists for).
  ///
  /// 2. When `releaseOnSleep` is set and a trusted (non-mismatched) peer is
  ///    *registered*, release each held peripheral — so it's freed rather than
  ///    left latched to a host that's about to be unreachable, and the other
  ///    Mac can take it on its next wake without a power-cycle. We deliberately
  ///    do *not* require the peer to be reachable this instant: if it is, we
  ///    also push it the released set so the handoff is immediate (job 3); if it
  ///    isn't (asleep, off the network), freeing the peripheral still lets that
  ///    Mac adopt it whenever it wakes, and our own `reclaimPeripheralsAfterWake`
  ///    brings back anything it didn't take. A lone Mac with no registered peer
  ///    keeps its bond — nothing to hand to, and re-pairing on every wake would
  ///    be pure churn.
  ///
  /// 3. If a trusted peer is reachable right now, proactively push it the
  ///    released set (`executeAdoptReleased`) so it grabs them immediately
  ///    instead of waiting to notice we're gone. Best-effort; see below.
  ///
  /// The IOBluetooth reads/removes run synchronously on `bluetoothQueue` (the
  /// only place IOBluetooth is touched) so they land before the radio powers
  /// down.
  private func prepareForSleep() {
    lastSleepStart = Date()
    connectedBeforeSleep = []
    peripheralsReleasedForSleep = []

    // Snapshot `peripherals` on main before hopping to the Bluetooth queue.
    let registered = peripherals
    guard !registered.isEmpty else { return }

    let networkStore = NetworkDeviceStore.shared
    // A trusted (non-mismatched) peer is *registered*, whether or not it's
    // reachable this instant.
    let hasTrustedPeer = networkStore.networkDevices.contains { $0.pendingFingerprint == nil }
    // The subset of that which is reachable *now* — the target for the
    // proactive push below.
    let presentPeer = networkStore.networkDevices.first(where: {
      $0.pendingFingerprint == nil && ($0.isActive || networkStore.isReachable($0.id))
    })
    // Release whenever a two-Mac handoff is configured — not only when the peer
    // is reachable this instant. Freeing the peripheral as we sleep means it's
    // never left latched to a sleeping host, so the other Mac can take it on its
    // next wake without a power-cycle; if the peer is unreachable now we simply
    // can't *push* (below) and it adopts on its own wake instead. A lone Mac
    // with no registered peer keeps its bond — there's nothing to hand to, and
    // re-pairing it on every wake would be pure churn. The wake reclaim brings
    // back whatever the peer didn't take (HOLDS_ONE-gated, so the two Macs never
    // fight over it).
    let shouldRelease =
      releaseOnSleep && PairingStore.shared.isPaired && hasTrustedPeer

    // If we're neither releasing nor going to chase peripherals on wake, skip
    // the IOBluetooth scan rather than block the (held) sleep transition to
    // build a `connectedBeforeSleep` snapshot no one will read.
    guard shouldRelease || autoReconnect else { return }

    let keepPaired: Set<String> =
      presentPeer == nil ? Set(registered.map(\.id).filter { needsTypedCode($0) }) : []

    var connectedIDs: [String] = []
    var releasedIDs: [String] = []
    bluetoothQueue.sync {
      for peripheral in registered {
        guard let device = IOBluetoothDevice(addressString: peripheral.id),
          device.isConnected()
        else { continue }
        connectedIDs.append(peripheral.id)
        guard shouldRelease, !keepPaired.contains(peripheral.id) else { continue }
        releaseForHandoff(device, id: peripheral.id)
        releasedIDs.append(peripheral.id)
      }
    }

    // Back on main (we never left it). Record what we were holding so the
    // wake reclaim can chase it, and reflect any releases in the UI.
    connectedBeforeSleep = Set(connectedIDs)
    peripheralsReleasedForSleep = Set(releasedIDs)
    for id in releasedIDs {
      // Keep the sleep-time disconnect notifications from arming the watcher;
      // `reclaimPeripheralsAfterWake` re-arms these explicitly on wake.
      noteIntentionalRelease(id)
      setConnectionState(.disconnected, for: id)
    }
    if !connectedIDs.isEmpty {
      Log.bluetooth.notice(
        "Before sleep: \(connectedIDs.count) connected, released \(releasedIDs.count)")
    }

    // Proactive handoff: we've just freed these locally, so ask the present
    // peer to take them right now instead of leaving it to notice we're gone
    // and adopt them. This is what makes the handoff feel immediate when the
    // other Mac is awake. Best-effort and layered on top of the release above
    // (which already happened): if the push is missed, the peer's reactive
    // adoption still recovers them. We briefly block the (held) sleep
    // transition for the receipt ack — once this returns the radio powers down
    // and any un-flushed frame is lost — but sleep anyway if it doesn't arrive
    // within the budget. The ack fires on a background queue, so blocking main
    // here can't deadlock the send.
    if let peer = presentPeer, !releasedIDs.isEmpty {
      let ackWait = DispatchSemaphore(value: 0)
      networkStore.executeAdoptReleased(addresses: releasedIDs, on: peer) { _ in
        ackWait.signal()
      }
      _ = ackWait.wait(timeout: .now() + Constants.sleepHandoffAckTimeout)
    }
  }

  /// Whether this Mac hands its peripherals off as it shuts down: only a Mac
  /// with a built-in battery.
  static let handsOffAtShutdown: Bool = {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
    else { return false }
    return sources.contains { source in
      let description =
        IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
      return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
    }
  }()

  /// Runs (on main) as the system shuts down, holding the shutdown until it
  /// returns. Hands the peripherals held here to the peer like
  /// `prepareForSleep`, but only on a laptop (`handsOffAtShutdown`) and once
  /// the peer answers a ping; otherwise they stay paired here.
  func handOffForShutdown() {
    let networkStore = NetworkDeviceStore.shared
    guard Self.handsOffAtShutdown, releaseOnSleep, PairingStore.shared.isPaired,
      let peer = networkStore.networkDevices.first, peer.pendingFingerprint == nil,
      peer.isActive || networkStore.isReachable(peer.id),
      peripherals.contains(where: { connectionState(for: $0.id) == .connected }),
      Self.waitForReply(
        timeout: Constants.shutdownPingTimeout,
        { reply in
          networkStore.executeCommand(
            .ping, on: peer, countsTowardRateLimit: false, completion: reply)
        })
    else { return }
    let registered = peripherals
    var releasedIDs: [String] = []
    bluetoothQueue.sync {
      for peripheral in registered {
        guard let device = IOBluetoothDevice(addressString: peripheral.id),
          device.isConnected()
        else { continue }
        releaseForHandoff(device, id: peripheral.id)
        releasedIDs.append(peripheral.id)
      }
    }
    guard !releasedIDs.isEmpty else { return }
    Log.bluetooth.notice("Before shutdown: handing \(releasedIDs.count) to \(peer.name)")
    _ = Self.waitForReply(timeout: Constants.sleepHandoffAckTimeout) { reply in
      networkStore.executeAdoptReleased(addresses: releasedIDs, on: peer, completion: reply)
    }
  }

  /// Lets go of `device` for a handoff: closes the connection if it keeps its
  /// pairing, otherwise removes the pairing. Call on `bluetoothQueue`.
  private func releaseForHandoff(_ device: IOBluetoothDevice, id: String) {
    if keepsPairing(id) {
      beginReleaseLease(id)
      _ = device.closeConnection()
    } else if device.responds(to: Selector(("remove"))) {
      device.perform(Selector(("remove")))
    } else {
      _ = device.closeConnection()
    }
  }

  /// Blocks until `send` replies or `timeout` passes, and returns whether it
  /// replied with success. `send` must reply off the calling queue.
  private static func waitForReply(
    timeout: TimeInterval,
    _ send: (@escaping (Result<Void, OutgoingFailure>) -> Void) -> Void
  ) -> Bool {
    let replied = DispatchSemaphore(value: 0)
    var result: Result<Void, OutgoingFailure>?
    send { reply in
      result = reply
      replied.signal()
    }
    guard replied.wait(timeout: .now() + timeout) == .success, case .success? = result else {
      return false
    }
    return true
  }

  /// Runs (on main) from `SleepMonitor` after wake. When auto-reconnect is on,
  /// arms the watcher for *everything this Mac was holding before sleep*
  /// (`connectedBeforeSleep`) so it chases back whatever didn't return on its
  /// own — the watcher's probe applies the read-only `HOLDS_ONE` peer check,
  /// so anything the peer legitimately took is left alone — and arms the
  /// polite *adoption* flavour for the rest of the registered set: the peer
  /// may have gone to sleep after this Mac did and left its peripherals
  /// behind with no one to hand them over (it can't be asked to release once
  /// it's unreachable). Also fires one immediate pair per peripheral we
  /// unpaired for sleep (`directReclaimAfterWake`). When off, runs just that reclaim for
  /// the sleep-released set — no watcher, same silent one-shot. Waits
  /// `Constants.wakeReclaimDelay` first so the network can reassociate (and
  /// bonded devices get a moment to reconnect on their own) before any
  /// unreachable-looking peer gets a peripheral grabbed back.
  private func reclaimPeripheralsAfterWake() {
    lastWake = Date()
    for (id, armedAt) in reconnectWatchlist
    where lastWake.timeIntervalSince(armedAt) > Constants.reconnectMaxWindow {
      disarmReconnect(id, reason: "ran out while asleep")
    }
    let connected = connectedBeforeSleep
    let released = peripheralsReleasedForSleep
    connectedBeforeSleep = []
    peripheralsReleasedForSleep = []
    // Even with nothing held before sleep there can be work to do: the
    // adoption sweep below picks up whatever an absent peer was holding.
    guard !connected.isEmpty || (autoReconnect && !peripherals.isEmpty) else { return }

    // Connection states are stale across sleep — a peripheral we left bonded
    // still reads `.connected`. Refresh from live IOBluetooth so the watcher
    // (and the Peripherals tab) see reality before we act on it.
    fetchConnectedPeripherals()

    DispatchQueue.main.asyncAfter(deadline: .now() + Constants.wakeReclaimDelay) {
      [weak self] in
      guard let self = self else { return }

      if self.autoReconnect {
        for id in connected {
          // Anything we unpaired for sleep is no longer "intentionally
          // released" now that we're awake and want it back.
          if released.contains(id) {
            self.intentionalReleases.removeValue(forKey: id)
            self.clearReleaseLease(id)
          }
          guard self.peripherals.contains(where: { $0.id == id }) else { continue }
          self.armReconnect(id)
        }
        // The rest of the registered set lived on the peer (or nowhere). If
        // the peer is gone too, those peripherals are stranded — adopt them.
        // Already-armed reclaims above are not downgraded by this sweep.
        self.armAdoptionOfUnheldPeripherals()
        // Start reclaiming the sleep-released set without waiting for a tick.
        self.directReclaimAfterWake(released)
        return
      }

      // Feature off: no watcher to arm — reclaim the sleep-released set with
      // the same silent one-shot direct pass the watcher path layers on.
      for id in released {
        self.intentionalReleases.removeValue(forKey: id)
        self.clearReleaseLease(id)
      }
      self.directReclaimAfterWake(released)
    }
  }

  /// One-shot direct reclaim of the peripherals we unpaired for sleep, run at
  /// wake (main queue) — alongside the watcher when auto-reconnect is on,
  /// alone when it's off. Covers the round trip
  /// where nothing adopted them while we slept (the other Mac stayed asleep or
  /// off the network): such a peripheral is bonded to no Mac, so it never
  /// reconnects on its own. Pairing pages it for the pair-watchdog window,
  /// allowing a keypress after opening the lid to wake it. Same
  /// `HOLDS_ONE` guard as every reclaim — a peripheral the peer is actively
  /// using is left alone — and silent throughout: a miss just times out into
  /// `.disconnected` and leaves the watcher probing. A pending full-set switch
  /// defers it until the flag clears (`deferredWakeReclaim`).
  private func directReclaimAfterWake(_ released: Set<String>) {
    guard !isFullSetSwitchPending else {
      deferredWakeReclaim.formUnion(released)
      return
    }
    for id in released {
      guard let peripheral = peripherals.first(where: { $0.id == id }),
        connectionState(for: id) == .disconnected
      else { continue }
      guard let device = NetworkDeviceStore.shared.networkDevices.first,
        device.pendingFingerprint == nil,
        PairingStore.shared.isPaired
      else {
        // No trusted peer to ask — none registered, or one flagged as a TOFU
        // identity mismatch. Either way it's ours; reclaim directly.
        connectPeripheral(
          peripheral,
          announcePairTimeout: false,
          completion: nil
        )
        continue
      }
      NetworkDeviceStore.shared.executeHoldsOne(address: id, on: device) { [weak self] result in
        // Completion fires on the connection queue — hop back before touching
        // main-only connection state.
        DispatchQueue.main.async {
          guard let self = self else { return }
          // `.success` = peer holds it (in use over there) → leave it.
          // Any `.failure` (peer says no, or unreachable) → take it back.
          guard case .failure = result,
            self.connectionState(for: id) == .disconnected
          else { return }
          guard !self.isFullSetSwitchPending else {
            self.deferredWakeReclaim.insert(id)
            return
          }
          self.connectPeripheral(
            peripheral,
            announcePairTimeout: false,
            completion: nil
          )
        }
      }
    }
  }

  /// Whether `date` fell while this Mac was asleep, including a tick that runs
  /// on wake before `reclaimPeripheralsAfterWake` does. Main-only.
  private func wasAsleep(at date: Date) -> Bool {
    date > lastSleepStart && (lastWake < lastSleepStart || date < lastWake)
  }

  /// Whether this Mac currently has a live Bluetooth connection to the
  /// peripheral with `address`. Answered off the live IOBluetooth state on
  /// `bluetoothQueue`; the completion fires on that queue. Used by the peer's
  /// `HOLDS_ONE` query so its wake-time reclaim skips peripherals we hold.
  func isHoldingPeripheral(address: String, completion: @escaping (Bool) -> Void) {
    bluetoothQueue.async {
      let connected = IOBluetoothDevice(addressString: address)?.isConnected() ?? false
      completion(connected)
    }
  }

  /// Register for every Bluetooth connect the OS sees, so the Peripherals
  /// tab updates immediately when the user pairs/connects a device via the
  /// system Bluetooth menu instead of via Magic Switch. The handler just
  /// re-snapshots state; that's cheap and avoids us trying to keep our
  /// own model in sync incrementally.
  private func registerForSystemBluetoothConnects() {
    globalConnectObserver = IOBluetoothDevice.register(
      forConnectNotifications: self,
      selector: #selector(handleSystemBluetoothConnect(_:fromDevice:))
    )
  }

  @objc private func handleSystemBluetoothConnect(
    _ notification: IOBluetoothUserNotification,
    fromDevice device: IOBluetoothDevice
  ) {
    guard let address = device.addressString else {
      DispatchQueue.main.async { [weak self] in self?.snapshotAfterSystemConnect() }
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.hasActiveReleaseLease(address) {
        self.enforceReleaseLease(for: device, address: address)
      } else {
        self.snapshotAfterSystemConnect()
      }
    }
  }

  /// Snapshot now, then fold any further connects within
  /// `connectSnapshotCoalesce` into one trailing snapshot. Main-only.
  private func snapshotAfterSystemConnect() {
    guard !connectSnapshotHeld else {
      connectSnapshotPending = true
      return
    }
    connectSnapshotHeld = true
    fetchConnectedPeripherals()
    DispatchQueue.main.asyncAfter(deadline: .now() + Constants.connectSnapshotCoalesce) {
      [weak self] in
      guard let self = self else { return }
      self.connectSnapshotHeld = false
      guard self.connectSnapshotPending else { return }
      self.connectSnapshotPending = false
      self.snapshotAfterSystemConnect()
    }
  }

  // MARK: - Public Methods

  /// Adds a peripheral to the managed list in connected state
  /// - Parameter peripheral: The peripheral to add
  func addPeripheral(_ peripheral: BluetoothPeripheral) {
    guard validateBluetoothState() else {
      setPeripheralError(String(localized: "Bluetooth is off."), for: peripheral.id)
      return
    }
    guard validateDeviceExists(peripheral) else { return }

    let newPeripheral = peripheral
    peripherals.append(newPeripheral)
    // Resolve the new row's live connection state (and register its disconnect
    // observer) right away. Without this the row reads `.disconnected` until
    // the next snapshot — i.e. the user has to leave and re-open the tab to
    // see an already-connected peripheral show as connected.
    fetchConnectedPeripherals()
  }

  /// Removes peripheral information from the system while maintaining it in
  /// the list. Main-only; the IOBluetooth work runs on `bluetoothQueue` —
  /// `remove` and `closeConnection` are synchronous bluetoothd IPC, seconds in
  /// the worst case against a dead or out-of-range device, and must never
  /// stall main.
  /// - Parameter peripheral: The peripheral to unregister
  /// - Parameter completion: Fires on main after the release has been issued
  ///   and its state change applied (a `.releasing` row is left as-is — the
  ///   handoff that painted it owns the row), for callers that sequence on it.
  ///   `false` means nothing was released; the failure has already been
  ///   reported inline, so the caller only has to stop.
  func unregisterFromPC(_ peripheral: BluetoothPeripheral, completion: ((Bool) -> Void)? = nil) {
    // Deliberate release: stop any auto-reconnect attempt for it.
    disarmReconnect(peripheral.id, reason: "released")
    stopConnectAttempt(peripheral.id)
    bondsAwaitingRepair.remove(peripheral.id)
    bluetoothQueue.async { [weak self] in
      guard let self = self else { return }
      let released = self.performUnregisterFromPC(peripheral)
      if let completion { DispatchQueue.main.async { completion(released) } }
    }
  }

  /// The IOBluetooth side of `unregisterFromPC`; runs on `bluetoothQueue`.
  @discardableResult
  private func performUnregisterFromPC(_ peripheral: BluetoothPeripheral) -> Bool {
    guard validateBluetoothState() else {
      setPeripheralError(String(localized: "Bluetooth is off."), for: peripheral.id)
      return false
    }
    guard let btDevice = getBluetoothDevice(for: peripheral) else {
      setPeripheralError(String(localized: "Not found."), for: peripheral.id)
      return false
    }

    let keepPairing = keepsPairing(peripheral.id)
    if keepPairing {
      // Hold the device free for the peer: a macOS auto-reconnect of the kept
      // bond here is re-closed while this window is active.
      beginReleaseLease(peripheral.id)
    }

    if !btDevice.isConnected() {
      Log.bluetooth.notice("Device is already disconnected: \(peripheral.name)")
      markDisconnectedAfterRelease(peripheral.id)
      return true
    }

    if !keepPairing, btDevice.responds(to: Selector(("remove"))) {
      // Suppress the imminent disconnect notification from re-arming the
      // watcher — we're handing this peripheral away on purpose.
      noteIntentionalRelease(peripheral.id)
      btDevice.perform(Selector(("remove")))
      Log.bluetooth.notice("Device information removed: \(peripheral.name)")
      markDisconnectedAfterRelease(peripheral.id)
      return true
    }

    // A peripheral that keeps its pairing, or a future macOS without `-remove`:
    // `closeConnection` breaks the session without unpairing (the device stays
    // in System Settings → Bluetooth's list) so the peer can take ownership.
    noteIntentionalRelease(peripheral.id)
    let result = btDevice.closeConnection()
    if result == kIOReturnSuccess || !btDevice.isConnected() {
      Log.bluetooth.notice("Disconnected \(peripheral.name) by closeConnection")
      markDisconnectedAfterRelease(peripheral.id)
      return true
    } else {
      // The release didn't happen, so no disconnect notification will arrive
      // to consume the flag — clear it so it can't suppress a later genuine
      // drop's auto-reconnect.
      clearIntentionalRelease(peripheral.id)
      clearReleaseLease(peripheral.id)
      Log.bluetooth.error(
        "Failed to release \(peripheral.name): closeConnection returned \(result)")
      setPeripheralError(String(localized: "Couldn't release."), for: peripheral.id)
      NotificationManager.showNotification(
        title: String(localized: "Couldn't Release Peripheral"),
        body:
          String(
            localized:
              "Magic Switch couldn't release \(peripheral.name) from this Mac. Try Forget This Device in System Settings → Bluetooth.",
            comment: "Forget This Device and System Settings → Bluetooth are macOS UI names"
          ),
        identifier: "unregister-failed-\(peripheral.id)"
      )
      return false
    }
  }

  /// Land `.disconnected` after a release — unless the row is mid-`.releasing`:
  /// the handoffs paint that before releasing (it's what keeps the re-entrancy
  /// guards seeing an in-flight transfer while the queue works) and own the
  /// row until their terminal branch resolves it.
  private func markDisconnectedAfterRelease(_ id: String) {
    let apply: () -> Void = { [weak self] in
      guard let self = self else { return }
      guard self.connectionStates[id] != .releasing else { return }
      self.setConnectionState(.disconnected, for: id)
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  /// Completely remove device from list
  func removeFromList(_ peripheral: BluetoothPeripheral) {
    guard peripherals.contains(where: { $0.id == peripheral.id }) else {
      Log.bluetooth.error("\(peripheral.name) does not exist in the list")
      return
    }
    peripherals.removeAll { $0.id == peripheral.id }
    // No longer ours — stop watching and forget any pending release flag.
    disarmReconnect(peripheral.id, reason: "removed")
    endCodeRequest(peripheral.id)
    if pinPairingAddresses.contains(peripheral.id) { pinPairingAddresses.remove(peripheral.id) }
    if keptPairingAddresses.contains(peripheral.id) { keptPairingAddresses.remove(peripheral.id) }
    intentionalReleases.removeValue(forKey: peripheral.id)
    clearReleaseLease(peripheral.id)
    Log.bluetooth.notice("\(peripheral.name) has been removed from the list")
  }

  /// Moves `peripheral` per `direction`. `toggle` is the dropdown row's click
  /// behavior: send it if it's on this Mac, take it if it isn't. `take` and
  /// `send` skip a peripheral that's already on the right Mac, so scripted
  /// triggers can repeat them safely. Any direction is ignored mid-handoff.
  /// Falls back to a plain local pair when there's no switchable peer to take
  /// from.
  func switchPeripheral(_ peripheral: BluetoothPeripheral, direction: SwitchDirection) {
    guard !isFullSetSwitchPending else { return }
    let networkStore = NetworkDeviceStore.shared
    let blocker = networkStore.switchBlocker()
    let canSwitch = blocker == nil
    switch connectionState(for: peripheral.id) {
    case .connected:
      guard direction != .take else { return }
      // The dropdown greys out a connected row when no Mac is reachable, and
      // for the same reason a scripted send must refuse here: with no peer to
      // hand to, `sendPeripheralToPeer` falls back to a plain local release,
      // stranding the peripheral on neither Mac. The fixed identifier
      // collapses a multi-peripheral command into one notification.
      if let blocker {
        NotificationManager.showNotification(
          title: String(localized: "Can't Switch"),
          body: blocker.userMessage,
          identifier: "switch-no-peer"
        )
        return
      }
      sendPeripheralToPeer(peripheral)
    case .disconnected:
      guard direction != .send else { return }
      if canSwitch {
        takePeripheralFromPeer(peripheral)
      } else {
        // No peer to ask — pair it to this Mac directly over Bluetooth.
        connectPeripheral(peripheral)
        if Self.retriesWithoutPeer(blocker) { armTakeReconnect(peripheral.id) }
      }
    case .connecting, .releasing:
      break  // handoff in flight
    }
  }

  /// Aborts the in-flight connect for `peripheral` — the dropdown's
  /// "Pairing…" row and the Peripherals tab's Cancel button route their
  /// clicks here. Superseding the attempt token
  /// orphans every path still in flight (the Bluetooth-queue preflight
  /// re-checks it before its destructive steps), and the watcher is stood
  /// down so a retry doesn't repaint "Pairing…" seconds later; an attempt
  /// that already removed the local bond reports that, since standing the
  /// watcher down leaves no one to rebuild it. Refused while a take's release
  /// round trip is on the wire — see `canCancelConnect`.
  func cancelConnect(_ peripheral: BluetoothPeripheral) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.cancelConnect(peripheral) }
      return
    }
    let id = peripheral.id
    guard stopConnectAttempt(id) else { return }
    disarmReconnect(id, reason: "pairing canceled")
    // Standing the watcher down leaves nothing to re-pair a bond this attempt
    // already removed, so that has to be said rather than retried.
    if consumeBondAwaitingRepair(id) {
      setPeripheralError(String(localized: "Pairing reset."), for: id)
      NotificationManager.showNotification(
        title: String(localized: "Pairing Was Reset"),
        body: String(
          localized:
            "You canceled re-pairing \(peripheral.name), so it's no longer paired with this Mac. Click it in the menu to pair again."
        ),
        identifier: "pair-failed-\(id)"
      )
    }
  }

  /// Whether `cancelConnect` would act on `id`: pairing, with no take release
  /// round trip still on the wire (see `takeReleasesInFlight`). Main-only.
  func canCancelConnect(_ id: String) -> Bool {
    connectionState(for: id) == .connecting && takeReleasesInFlight[id] == nil
  }

  /// Supersedes `id`'s in-flight connect, stops its pair and lands the row on
  /// `.disconnected`, when `canCancelConnect` allows it. Main-only.
  @discardableResult
  private func stopConnectAttempt(_ id: String) -> Bool {
    guard canCancelConnect(id) else { return false }
    _ = beginConnectAttempt(for: id)
    tearDownPairAttempt(for: id)
    setConnectionState(.disconnected, for: id)
    return true
  }

  /// Asks the peer to release just this peripheral, then pairs it
  /// locally. Used by the Peripherals tab's "Take" button and by
  /// the menu's per-peripheral switch. Apple's Magic devices
  /// only honor one host at a time, so `IOBluetoothDevicePair.start()`
  /// would hang otherwise.
  ///
  /// Falls back to a plain local pair if there's no trusted paired peer, if
  /// neither Bonjour nor the last reachability probe (which also tries BLE)
  /// sees it, or if the release request can't reach it.
  ///
  /// If the take fails — or the peer releases but the local connect doesn't
  /// take (a stuck device needing a power-cycle) — the auto-reconnect watcher
  /// keeps trying, gated by `HOLDS_ONE` so it never grabs a device the peer is
  /// actually holding.
  func takePeripheralFromPeer(_ peripheral: BluetoothPeripheral) {
    guard !isFullSetSwitchPending else { return }
    let networkStore = NetworkDeviceStore.shared
    guard let device = networkStore.networkDevices.first,
      PairingStore.shared.isPaired,
      device.pendingFingerprint == nil,
      device.isActive || networkStore.isReachable(device.id)
    else {
      connectPeripheral(peripheral)
      if Self.retriesWithoutPeer(networkStore.switchBlocker()) {
        armTakeReconnect(peripheral.id)
      }
      return
    }

    // Peripheral is arriving at this Mac — flash the receiving arrow, the same
    // signal the full-set take raises on the menu-bar icon.
    NotificationCenter.default.post(name: .magicSwitchPeripheralIncoming, object: nil)
    setConnectionState(.connecting, for: peripheral.id)
    // This early watchdog covers the network round trip; the local connect
    // below re-arms it under its own attempt token.
    let attempt = beginConnectAttempt(for: peripheral.id)
    schedulePairWatchdog(for: peripheral, announceTimeout: true, attempt: attempt)
    takeReleasesInFlight[peripheral.id, default: 0] += 1
    networkStore.executeUnregisterOne(address: peripheral.id, on: device) {
      [weak self] result in
      // Fires on the connection queue; hop to main for the watcher/state
      // work below. A peer command can supersede the attempt mid-flight, and
      // a superseded release's outcome must not restart the connect or arm
      // the watcher.
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.endTakeRelease(peripheral.id)
        guard self.isCurrentAttempt(attempt, for: peripheral.id) else { return }
        switch result {
        case .success:
          // Peer released it; grab it locally. Arm the watcher too, so a local
          // connect that fails (e.g. the device is in the stuck state and needs
          // a power-cycle) keeps retrying instead of leaving it on neither Mac.
          // It self-disarms once we're connected.
          self.connectPeripheralFromPeer(peripheral)
          self.armTakeReconnect(peripheral.id)
        case .failure(.connectionFailed), .failure(.connectTimeout):
          // We never got a TCP connection up, so the peer's machine is
          // unreachable (asleep, off the network, app not running) and isn't
          // holding the peripheral anymore — a Mac that drops off the network
          // has already released its Bluetooth devices. Pair locally instead
          // of stranding the user with an error they can't act on, and arm the
          // watcher as the same retry safety net. We deliberately don't grab on
          // post-connect failures (next case): if the connection opened, the
          // peer's machine is awake and may still actively hold the peripheral.
          self.connectPeripheralFromPeer(peripheral)
          self.armTakeReconnect(peripheral.id)
        case .failure(let err):
          // Reachable peer but the release errored, so we can't be sure it let
          // go. Don't grab it outright (that could yank it from a peer that did
          // take it); arm the HOLDS_ONE-gated watcher, which reclaims it only
          // once the peer confirms it isn't holding it — and recovers the case
          // where the peer released but the ack was lost.
          self.setConnectionState(.disconnected, for: peripheral.id)
          self.armTakeReconnect(peripheral.id, peerMayStillBeReleasing: true)
          self.setPeripheralError(String(localized: "Switch failed."), for: peripheral.id)
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Switch"),
            body:
              String(
                localized:
                  "\(device.name) didn't release \(peripheral.name). \(err.userMessage)"),
            identifier: "take-failed-\(peripheral.id)"
          )
        }
      }
    }
  }

  /// The inverse direction: release the peripheral locally, wait for the
  /// IOBluetooth-level disconnect to land, then ask the peer to take it.
  /// Used by the Peripherals tab's "Send" button and by the
  /// menu's per-peripheral switch when the peripheral is
  /// currently on this Mac.
  ///
  /// Preflights the peer with a `.ping` *before* releasing anything: `isActive`
  /// (Bonjour) can lag reality by the mDNS TTL, so a PING that handshakes and
  /// acks is the authoritative "the peer's app is up and will accept a command"
  /// check. If it fails we keep the peripheral on this Mac untouched rather than
  /// release it into a peer that can't pick it up (stranding it on neither).
  /// Falls back to a plain local unregister only when there's no paired peer to
  /// hand to. Mirrors the full-set handoff preflight in
  /// `AppDelegate.handleSwitchAction`.
  ///
  /// If the peer dies *after* the preflight but before it takes the peripheral,
  /// it's rolled back onto this Mac rather than left stranded, once the peer
  /// confirms (`HOLDS_ONE`) it isn't holding it.
  func sendPeripheralToPeer(_ peripheral: BluetoothPeripheral) {
    guard !isFullSetSwitchPending else { return }
    let networkStore = NetworkDeviceStore.shared
    guard let device = networkStore.networkDevices.first, PairingStore.shared.isPaired else {
      // No peer to hand off to — releasing locally is the only thing we can do.
      unregisterFromPC(peripheral)
      return
    }
    // Show "Sending…" right away so the row greys out and stops accepting
    // clicks while the preflight below runs — it can take up to 5s, and until
    // it returns the button would otherwise still read "Send". On preflight
    // failure we revert to `.connected`; on success `performSendHandoff`
    // re-asserts `.releasing` from its `unregisterFromPC` completion (the
    // release lands `.disconnected` first, for at most a queue hop).
    setConnectionState(.releasing, for: peripheral.id)
    networkStore.executeCommand(.ping, on: device) { [weak self] preflight in
      DispatchQueue.main.async {
        guard let self = self else { return }
        switch preflight {
        case .failure(let err):
          // Peer unreachable — nothing released, peripheral stays on this Mac.
          self.setConnectionState(.connected, for: peripheral.id)
          self.setPeripheralError(String(localized: "Switch failed."), for: peripheral.id)
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Switch"),
            body: String(localized: "Kept \(peripheral.name) on this Mac. \(err.userMessage)"),
            identifier: "send-preflight-failed-\(peripheral.id)"
          )
        case .success:
          self.performSendHandoff(peripheral, to: device)
        }
      }
    }
  }

  /// Release `peripheral` locally, wait for the IOBluetooth-level disconnect,
  /// then ask the peer to take it. Split out of `sendPeripheralToPeer` so the
  /// `.ping` preflight gates entry — by the time we get here the peer has just
  /// acked, but it can still die before `CONNECT_ONE`, so the failure arms
  /// re-pair this Mac rather than strand the peripheral.
  private func performSendHandoff(_ peripheral: BluetoothPeripheral, to device: NetworkDevice) {
    // Peripheral is leaving this Mac for the peer — flash the sending arrow.
    NotificationCenter.default.post(name: .magicSwitchPeripheralOutgoing, object: nil)
    unregisterFromPC(peripheral) { [weak self] released in
      guard let self else { return }
      // Nothing left this Mac, so there is nothing for the peer to take; the
      // release path has already said why.
      guard released else {
        self.setConnectionState(.connected, for: peripheral.id)
        return
      }
      self.continueSendHandoff(peripheral, to: device)
    }
  }

  /// Rest of the send handoff, entered once the local release has been
  /// issued. The row has read "Sending…" since `sendPeripheralToPeer`
  /// painted it (the release path leaves `.releasing` rows alone); the
  /// disconnect notification and the periodic fetch both skip a `.releasing`
  /// row, so it persists until a terminal branch resolves it.
  private func continueSendHandoff(_ peripheral: BluetoothPeripheral, to device: NetworkDevice) {
    let networkStore = NetworkDeviceStore.shared
    // Re-assert defensively — the mirror of the peer's "Pairing…".
    setConnectionState(.releasing, for: peripheral.id)
    waitForLocalDisconnect(of: [peripheral.id]) { [weak self] success in
      guard let self = self else { return }
      guard success else {
        // It never disconnected, so it's still on this Mac — adopt it (or
        // re-pair it if it dropped meanwhile), as the full-set rollback does.
        self.connectPeripheral(peripheral)
        NotificationManager.showNotification(
          title: String(localized: "Couldn't Switch"),
          body: String(localized: "\(peripheral.name) didn't disconnect from this Mac."),
          identifier: "send-disconnect-failed-\(peripheral.id)"
        )
        return
      }
      let sentAt = Date()
      let typedCode = self.needsTypedCode(peripheral.id)
      networkStore.executeConnectOne(address: peripheral.id, on: device) { [weak self] result in
        guard let self = self else { return }
        switch result {
        case .success:
          // Peer took it — it now lives over there, so we're disconnected.
          self.setConnectionState(.disconnected, for: peripheral.id)
        case .failure(let err) where !err.reachedPeer:
          // Peer acked the preflight but CONNECT_ONE never reached it, so it
          // didn't take the peripheral. We already released it locally, so roll
          // it back onto this Mac rather than strand it on neither — the same
          // recovery the full-set handoff does — and arm the watcher in case
          // the reconnect needs a power-cycle.
          self.clearIntentionalRelease(peripheral.id)
          self.connectPeripheral(peripheral)
          self.armReconnect(peripheral.id)
          let body: String
          switch err {
          case .connectionFailed, .connectTimeout:
            body = String(
              localized:
                "Couldn't send \(peripheral.name) to \(device.name). Reconnecting it to this Mac.")
          default:
            body = String(
              localized: "Couldn't send \(peripheral.name) to \(device.name). \(err.userMessage)")
          }
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Switch"),
            body: body,
            identifier: "send-connect-failed-\(peripheral.id)"
          )
        case .failure(let err):
          // CONNECT_ONE reached the peer, so it may have taken the peripheral.
          // Don't grab it back outright (that could yank it from a peer that
          // did take it); reclaim it only if the peer says it isn't holding it.
          self.clearIntentionalRelease(peripheral.id)
          // We did release it locally, so we're disconnected regardless of
          // where it ended up; clear the "Sending…" row.
          self.setConnectionState(.disconnected, for: peripheral.id)
          if err.peerReplied || !typedCode {
            DispatchQueue.main.async {
              self.reclaimUnheld(
                [peripheral], from: device, sentAt: sentAt, peerReplied: err.peerReplied)
            }
          }
          self.setPeripheralError(String(localized: "Switch failed."), for: peripheral.id)
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Switch"),
            body:
              String(
                localized: "Couldn't send \(peripheral.name) to \(device.name). \(err.userMessage)"),
            identifier: "send-connect-failed-\(peripheral.id)"
          )
        }
      }
    }
  }

  /// Polls IOBluetooth (not the cached `connectionStates`) every 0.5s for up
  /// to `Constants.releaseDisconnectTimeout`, waiting for every device in
  /// `ids` to actually disconnect. Call on main; the completion fires on main.
  func waitForLocalDisconnect(
    of ids: [String],
    completion: @escaping (Bool) -> Void
  ) {
    let deadline = Date().addingTimeInterval(Constants.releaseDisconnectTimeout)
    func check() {
      bluetoothQueue.async {
        let anyConnected = ids.contains {
          IOBluetoothDevice(addressString: $0)?.isConnected() ?? false
        }
        DispatchQueue.main.async {
          if !anyConnected {
            completion(true)
          } else if Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check() }
          } else {
            completion(false)
          }
        }
      }
    }
    // First check fires immediately; callers enter from `unregisterFromPC`'s
    // completion, after the disconnects were issued on `bluetoothQueue`, so
    // the peripherals are often already gone. Polled retry covers the few
    // cases where they aren't.
    check()
  }

  // MARK: - Full-Set Handoff Display

  /// Mark every registered peripheral "Sending…" for the menu-bar full-set
  /// handoff (the per-peripheral send drives its own row in `performSendHandoff`).
  /// Call after the local releases land; pair with `finishFullSetRelease()` or
  /// `rollBackFullSetRelease()`.
  func beginFullSetRelease() {
    for peripheral in peripherals { setConnectionState(.releasing, for: peripheral.id) }
  }

  /// End the full-set "Sending…" display once the peripherals live on the peer.
  func finishFullSetRelease() {
    for peripheral in peripherals { setConnectionState(.disconnected, for: peripheral.id) }
  }

  /// Bring a full-set send that never reached the peer back onto this Mac:
  /// re-pair what left, adopt what didn't, and let a later disconnect re-arm
  /// the watcher.
  func rollBackFullSetRelease() {
    for peripheral in peripherals { connectPeripheral(peripheral) }
  }

  /// Bring back what `peer` doesn't hold after a full-set send that reached
  /// it but didn't complete; see `reclaimUnheld`. Without its reply, keyboards
  /// that need a typed code are left to its retries.
  func rollBackFullSetRelease(from peer: NetworkDevice, sentAt: Date, peerReplied: Bool) {
    finishFullSetRelease()
    reclaimUnheld(
      peripherals.filter { peerReplied || !needsTypedCode($0.id) }, from: peer, sentAt: sentAt,
      peerReplied: peerReplied)
  }

  /// Reconnects whichever of `sent` `peer` doesn't hold, after a send that
  /// reached it but didn't complete. Without its reply, the check waits until
  /// the connect attempts it started on receipt have timed out (a receiver
  /// that keeps retrying replies before pairing). One `peer`
  /// can't be asked about goes to the watcher, which asks again. Only
  /// peripherals still registered and idle here are reclaimed. Main-only.
  private func reclaimUnheld(
    _ sent: [BluetoothPeripheral], from peer: NetworkDevice, sentAt: Date, peerReplied: Bool
  ) {
    let isIdle = { (id: String) in
      self.peripherals.contains(where: { $0.id == id })
        && self.connectionState(for: id) == .disconnected && !self.isFullSetSwitchPending
    }
    let peerAttemptsOver = sentAt.addingTimeInterval(
      OutgoingConnection.maxDialTime + Constants.pairTimeout + 5)
    let wait = peerReplied ? 0 : max(0, peerAttemptsOver.timeIntervalSinceNow)
    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
      for peripheral in sent where isIdle(peripheral.id) {
        NetworkDeviceStore.shared.executeHoldsOne(address: peripheral.id, on: peer) { result in
          DispatchQueue.main.async {
            guard isIdle(peripheral.id) else { return }
            switch result {
            case .success:
              Log.bluetooth.notice("\(peer.name) holds \(peripheral.name); leaving it there")
            case .failure(.remoteOperationFailed):
              self.connectPeripheral(peripheral)
              self.armReconnect(peripheral.id)
            case .failure where self.autoReconnect:
              self.armReconnect(peripheral.id)
            case .failure:
              self.connectPeripheral(peripheral)
            }
          }
        }
      }
    }
  }

  func connectPeripheral(_ peripheral: BluetoothPeripheral) {
    connectPeripheral(
      peripheral,
      announcePairTimeout: true,
      refreshStaleBondOnFailedOpen: true,
      completion: nil
    )
  }

  func connectPeripheralFromPeer(_ peripheral: BluetoothPeripheral) {
    connectPeripheralFromPeer(peripheral, completion: nil)
  }

  func connectPeripheralFromPeer(
    _ peripheral: BluetoothPeripheral,
    completion: ((Bool) -> Void)?
  ) {
    connectPeripheral(
      peripheral,
      announcePairTimeout: true,
      refreshStaleBondOnFailedOpen: true,
      completion: completion
    )
  }

  /// Connects `peripherals`; `completion` reports whether every one ended
  /// connected. Their pairings run one at a time (see `queuedPairs`), keyboards
  /// that need a typed code last.
  func connectPeripherals(
    _ peripherals: [BluetoothPeripheral], armForTakeover: Bool = false,
    completion: ((Bool) -> Void)? = nil
  ) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.connectPeripherals(
          peripherals, armForTakeover: armForTakeover, completion: completion)
      }
      return
    }
    let results = DispatchGroup()
    var allConnected = true
    let ordered =
      peripherals.filter { !needsTypedCode($0.id) } + peripherals.filter { needsTypedCode($0.id) }
    for peripheral in ordered {
      results.enter()
      connectPeripheralFromPeer(peripheral) { success in
        allConnected = allConnected && success
        results.leave()
      }
      if armForTakeover { armReconnectForTakeover(peripheral.id) }
    }
    results.notify(queue: .main) { completion?(allConnected) }
  }

  /// Connects `peripherals` the peer released to this Mac with CONNECT_ALL or
  /// CONNECT_ONE. With the watcher on it keeps retrying any that don't connect
  /// and calls `completion(true)` before pairing; otherwise `completion`
  /// reports whether every one connected. Main-only.
  func acceptHandoff(
    _ peripherals: [BluetoothPeripheral], completion: @escaping (Bool) -> Void
  ) {
    guard autoReconnect,
      IOBluetoothHostController.default().powerState != kBluetoothHCIPowerStateOFF
    else {
      connectPeripherals(peripherals, completion: completion)
      return
    }
    connectPeripherals(peripherals)
    for peripheral in peripherals {
      armReconnectForTakeover(peripheral.id, peerMayStillBeReleasing: true)
    }
    completion(true)
  }

  /// - Parameter announcePairTimeout: whether this attempt's failures — the
  ///   pair-watchdog timeout and every pre-flight/synchronous failure routed
  ///   through `failConnectAttempt` — are surfaced to the user. Interactive
  ///   callers pass `true`; the auto-reconnect watcher passes `false` so its
  ///   retries against a stuck device don't spam notifications or strobe the
  ///   inline row error.
  /// - Parameter refreshStaleBondOnFailedOpen: whether a bonded device that
  ///   refuses `openConnection()` may have its local pairing record removed
  ///   and re-paired within the same attempt. A record that says
  ///   `paired=true` while the device refuses the bonded connect is the
  ///   stale-bond signature: the device actually answers to the other Mac
  ///   (a handoff outside the app, or desynced state). The record is only
  ///   removed when the device answers a page (`answersPage`). The watcher's
  ///   reclaim retries pass `false` and keep retrying the plain open.
  private func connectPeripheral(
    _ peripheral: BluetoothPeripheral,
    announcePairTimeout: Bool,
    refreshStaleBondOnFailedOpen: Bool = false,
    completion: ((Bool) -> Void)?
  ) {
    if let completion = completion {
      addConnectResultWaiter(for: peripheral.id, completion)
    }
    clearIntentionalRelease(peripheral.id)
    clearReleaseLease(peripheral.id)
    setConnectionState(.connecting, for: peripheral.id)
    let attempt = beginConnectAttempt(for: peripheral.id)
    schedulePairWatchdog(for: peripheral, announceTimeout: announcePairTimeout, attempt: attempt)

    bluetoothQueue.async { [weak self] in
      guard let self = self, self.isCurrentAttempt(attempt, for: peripheral.id) else { return }

      guard let btDevice = IOBluetoothDevice(addressString: peripheral.id) else {
        Log.bluetooth.error("\(peripheral.name) not found")
        self.failConnectAttempt(
          id: peripheral.id, name: peripheral.name,
          inline: String(localized: "Not found."),
          notifyTitle: String(localized: "Couldn't Connect"),
          notifyBody:
            String(
              localized:
                "Magic Switch couldn't find \(peripheral.name). Remove it and add it again from Available Peripherals."
            ),
          attempt: attempt
        )
        return
      }

      guard IOBluetoothHostController.default().powerState != kBluetoothHCIPowerStateOFF else {
        Log.bluetooth.notice("Bluetooth is turned off")
        // Inline only: a full-set switch loops over every registered
        // peripheral, and a radio that's off would fan one notification
        // out per row.
        self.failConnectAttempt(
          id: peripheral.id, name: peripheral.name,
          inline: String(localized: "Bluetooth is off."),
          notifyBody: "", notify: false,
          attempt: attempt
        )
        return
      }

      // Already bonded to this Mac. A peripheral we're holding that merely
      // dropped — power cycle, briefly out of range, wake — keeps its link
      // key, so macOS reconnects it on its own. Running
      // `IOBluetoothDevicePair.start()` on a bonded device re-runs bonding and
      // forces a disconnect/reconnect cycle that fights that reconnect (and
      // strands the UI at "Pairing…" — the pair callback never fires for an
      // already-connected device, and `fetchConnectedPeripherals` won't
      // overwrite the in-flight `.connecting`). So adopt the live connection,
      // or just open one — never re-pair up front. The bonded open is the
      // same cheap connect System Settings performs, and on a takeover it's
      // what works the moment the peer's release has landed; only a device
      // that refuses it escalates to the bond refresh below.
      if btDevice.isConnected() || btDevice.isPaired() {
        var openResult = kIOReturnSuccess
        if !btDevice.isConnected() {
          openResult = btDevice.openConnection()
        }
        if btDevice.isConnected() {
          guard self.isCurrentAttempt(attempt, for: peripheral.id) else { return }
          self.setConnectionState(.connected, for: peripheral.id)
          self.registerForDisconnect(device: btDevice, address: peripheral.id)
          return
        }
        Log.bluetooth.error("openConnection to bonded \(peripheral.name) failed: \(openResult)")
        // A cancel during the (blocking) open must not escalate into a bond
        // teardown the stopped attempt can never pair back.
        guard self.isCurrentAttempt(attempt, for: peripheral.id) else { return }
        guard refreshStaleBondOnFailedOpen, !self.keepsPairing(peripheral.id),
          btDevice.responds(to: Selector(("remove"))),
          self.answersPage(btDevice)
        else {
          // Bonded but didn't come up (still booting / out of range / link
          // failure). macOS or the watcher's next probe may still bring it
          // back, but an interactive Connect that lands here previously
          // discarded the openConnection result and looked like nothing
          // happened.
          self.failConnectAttempt(
            id: peripheral.id, name: peripheral.name,
            inline: String(localized: "Couldn't connect."),
            notifyTitle: String(localized: "Couldn't Connect"),
            notifyBody:
              String(
                localized:
                  "Couldn't connect \(peripheral.name). It may be off, out of range, or connected to your other Mac."
              ),
            suggestPowerCycle: true,
            attempt: attempt
          )
          return
        }
        // Preserve the bond if macOS reconnected it while the request was in
        // flight.
        guard self.isCurrentAttempt(attempt, for: peripheral.id) else { return }
        if btDevice.isConnected() {
          self.setConnectionState(.connected, for: peripheral.id)
          self.registerForDisconnect(device: btDevice, address: peripheral.id)
          return
        }
        self.removeStaleBond(
          of: btDevice, id: peripheral.id, name: peripheral.name, attempt: attempt
        ) { refreshed in
          // The settle yields the queue, so a cancel or a newer attempt can
          // land in the gap.
          guard self.isCurrentAttempt(attempt, for: peripheral.id) else { return }
          self.startDevicePair(
            for: peripheral, device: refreshed, attempt: attempt)
        }
        return
      }

      self.startDevicePair(
        for: peripheral, device: btDevice, attempt: attempt)
    }
  }

  /// Pairs `device` from scratch under `attempt` once `admitPair` lets it
  /// through. Runs on `bluetoothQueue`; the success path continues in
  /// `devicePairingFinished(_:error:)`.
  private func startDevicePair(
    for peripheral: BluetoothPeripheral,
    device: IOBluetoothDevice,
    attempt: UInt64
  ) {
    DispatchQueue.main.async {
      self.admitPair(PairRequest(peripheral: peripheral, device: device, attempt: attempt))
    }
  }

  /// Creates, installs and starts `request`'s pair, or queues the request
  /// while another peripheral's pair is in flight or settling. The watchdog
  /// keeps running while queued, so the whole attempt fits the peer's
  /// `handoffBodyTimeout`. The pair must be created here, never before
  /// queuing. Main-only.
  private func admitPair(_ request: PairRequest) {
    let peripheral = request.peripheral
    let id = peripheral.id
    let attempt = request.attempt
    // A cancel (or a newer attempt) can supersede this one while the
    // preflight runs; a pair installed after that would page on with no
    // watchdog to stop it.
    guard isCurrentAttempt(attempt, for: id) else { return }
    guard connectionState(for: id) == .connecting else {
      tearDownPairAttempt(for: id)
      return
    }
    guard peripherals.contains(where: { $0.id == id }) else {
      tearDownPairAttempt(for: id)
      setConnectionState(.disconnected, for: id)
      return
    }
    if pairSettling || pendingPairs.keys.contains(where: { $0 != id }) {
      let rank = { (key: String) in
        (self.pairTimeoutShouldAnnounce[key] == true ? 0 : 2) + (self.needsTypedCode(key) ? 1 : 0)
      }
      let ownRank = rank(id)
      if let index = queuedPairs.firstIndex(where: { rank($0.peripheral.id) > ownRank }) {
        queuedPairs.insert(request, at: index)
      } else {
        queuedPairs.append(request)
      }
      Log.bluetooth.notice("Pairing queued for \(peripheral.name) (\(peripheral.id))")
      return
    }
    guard let devicePair = IOBluetoothDevicePair(device: request.device) else {
      Log.bluetooth.error("Failed to initialize pairing for \(peripheral.name)")
      failConnectAttempt(
        id: peripheral.id, name: peripheral.name,
        inline: String(localized: "Pairing failed."),
        notifyBody:
          String(
            localized:
              "Couldn't start pairing with \(peripheral.name). Turn it off and on, then try again."),
        attempt: attempt
      )
      return
    }
    devicePair.delegate = self
    if let replaced = pendingPairs[id] {
      stopPair(replaced)
      endCodeRequest(id)
    }
    pendingPairs[id] = devicePair
    pendingPairAttempts[id] = attempt

    bluetoothQueue.async {
      guard self.isCurrentAttempt(attempt, for: id) else {
        DispatchQueue.main.async { self.dropPendingPair(devicePair, for: id) }
        return
      }
      let pairResult = devicePair.start()
      guard pairResult != kIOReturnSuccess else {
        Log.bluetooth.notice("Pairing started for \(peripheral.name) (\(peripheral.id))")
        DispatchQueue.main.async {
          guard self.pendingPairs[id] === devicePair else { return }
          self.armPairStall(devicePair, for: id, name: peripheral.name)
        }
        return
      }
      Log.bluetooth.error(
        "Failed to start pairing with \(peripheral.name). Error code: \(pairResult)")
      DispatchQueue.main.async { self.dropPendingPair(devicePair, for: id) }
      self.failConnectAttempt(
        id: peripheral.id, name: peripheral.name,
        inline: String(localized: "Pairing failed."),
        notifyBody:
          String(
            localized:
              "Couldn't start pairing with \(peripheral.name). Turn it off and on, then try again."
          ),
        attempt: attempt
      )
    }
  }

  /// (Re)starts the stall limit for `devicePair`, which must be the running
  /// pairing. Main-only.
  private func armPairStall(
    _ devicePair: IOBluetoothDevicePair, for id: String, name: String,
    limit: TimeInterval = Constants.pairStallTimeout
  ) {
    pairStallTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + limit)
    timer.setEventHandler { [weak self] in
      guard let self = self, self.pendingPairs[id] === devicePair,
        let attempt = self.pendingPairAttempts[id]
      else { return }
      self.handlePairTimeout(
        address: id, name: name, attempt: attempt,
        reason: "Pairing \(name) (\(id)) made no progress for \(Int(limit))s")
    }
    timer.resume()
    pairStallTimer = timer
  }

  /// Main-only.
  private func admitNextQueuedPair() {
    while pendingPairs.isEmpty, !queuedPairs.isEmpty {
      admitPair(queuedPairs.removeFirst())
    }
  }

  /// Runs behind any `start()` already queued on `bluetoothQueue`, so a pair
  /// stopped before it started can't start afterwards.
  private func stopPair(_ devicePair: IOBluetoothDevicePair) {
    bluetoothQueue.async { devicePair.stop() }
  }

  /// Identity-guarded: a newer attempt may already have replaced the entry.
  /// Main-only.
  private func dropPendingPair(_ devicePair: IOBluetoothDevicePair, for id: String) {
    guard pendingPairs[id] === devicePair else { return }
    pendingPairs.removeValue(forKey: id)
    pendingPairAttempts.removeValue(forKey: id)
  }

  /// Removes a local pairing record judged stale so the caller can re-pair
  /// from scratch, then hands a re-fetched device handle to `completion` back
  /// on `bluetoothQueue` — the old handle still reports the removed bond.
  /// Called on `bluetoothQueue`.
  ///
  /// `-remove` tears the bond down asynchronously in the Bluetooth daemon, so
  /// the settle waits for it rather than polling (there's no condition to poll
  /// — just "give the daemon a moment"). It waits by *yielding* the queue:
  /// `bluetoothQueue` is serial and shared by every in-flight attempt, so
  /// sleeping on it held every other peripheral's connect behind this one
  /// peripheral's unbond — which is what made a multi-peripheral switch fail
  /// by queue position, the later rows spending longest bonded to no Mac at
  /// all.
  private func removeStaleBond(
    of btDevice: IOBluetoothDevice, id: String, name: String, attempt: UInt64,
    completion: @escaping (IOBluetoothDevice) -> Void
  ) {
    guard btDevice.responds(to: Selector(("remove"))) else {
      Log.bluetooth.error("Cannot refresh stale pairing for \(name): remove selector unavailable")
      completion(btDevice)
      return
    }
    guard isCurrentAttempt(attempt, for: id) else { return }
    btDevice.perform(Selector(("remove")))
    Log.bluetooth.notice("Removed stale local pairing before taking \(name)")
    // `remove` blocks, so a cancel, a timeout or a release can land meanwhile.
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let current = self.isCurrentAttempt(attempt, for: id)
      let watched = self.reconnectWatchlist[id] != nil
      if current || watched || self.connectionState(for: id) == .connecting {
        self.noteBondAwaitingRepair(id)
        if current || watched { self.armReconnectForBondRepair(id) }
      } else if self.intentionalReleases[id] == nil {
        self.setPeripheralError(String(localized: "Pairing reset."), for: id)
        NotificationManager.showNotification(
          title: String(localized: "Pairing Was Reset"),
          body: Self.bondResetBody(name),
          identifier: "pair-failed-\(id)"
        )
      }
    }
    bluetoothQueue.asyncAfter(deadline: .now() + Constants.unbondSettle) {
      completion(IOBluetoothDevice(addressString: id) ?? btDevice)
    }
  }

  /// Record that `id`'s local bond is gone until something re-pairs it, so a
  /// failure can report the pairing as reset rather than merely failed.
  private func noteBondAwaitingRepair(_ id: String) {
    let apply: () -> Void = { [weak self] in self?.bondsAwaitingRepair.insert(id) }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  /// Whether `id`'s bond was removed and never restored, clearing the record.
  /// Main-only.
  private func consumeBondAwaitingRepair(_ id: String) -> Bool {
    bondsAwaitingRepair.remove(id) != nil
  }

  /// Give `id` a full `reconnectMaxWindow` of watcher retries from now.
  /// Removing a bond is a debt this Mac just took on, so the retries that pay
  /// it can't inherit whatever was left of the original drop's window —
  /// `armReconnect` deliberately preserves that earlier deadline, which on an
  /// entry armed minutes ago leaves almost no time to re-pair. A peripheral
  /// whose caller never armed the watcher gets armed here for the same reason.
  /// Leaves an existing entry's reclaim/adoption flavour alone.
  private func armReconnectForBondRepair(_ id: String) {
    let apply: () -> Void = { [weak self] in
      guard let self = self else { return }
      guard self.reconnectWatchlist[id] != nil else {
        self.armReconnect(id)
        return
      }
      self.reconnectWatchlist[id] = Date()
      Log.bluetooth.notice("Auto-reconnect: restarted the retry window for \(id)")
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  /// Disconnect device. Like `unregisterFromPC`, the IOBluetooth work runs on
  /// `bluetoothQueue` — `closeConnection` is synchronous bluetoothd IPC.
  func disconnectPeripheral(_ peripheral: BluetoothPeripheral) {
    bluetoothQueue.async { [weak self] in
      self?.performDisconnectPeripheral(peripheral)
    }
  }

  /// The IOBluetooth side of `disconnectPeripheral`; runs on `bluetoothQueue`.
  private func performDisconnectPeripheral(_ peripheral: BluetoothPeripheral) {
    guard IOBluetoothHostController.default().powerState != kBluetoothHCIPowerStateOFF else {
      Log.bluetooth.notice("Bluetooth is turned off")
      return
    }

    guard let btDevice = IOBluetoothDevice(addressString: peripheral.id) else {
      Log.bluetooth.error("\(peripheral.name) not found")
      return
    }

    if !btDevice.isConnected() {
      Log.bluetooth.notice("\(peripheral.name) is already disconnected")
      setConnectionState(.disconnected, for: peripheral.id)
      return
    }

    // Deliberate disconnect: stop watching it and keep the resulting
    // disconnect notification from re-arming the watcher.
    disarmReconnect(peripheral.id, reason: "disconnected")
    noteIntentionalRelease(peripheral.id)
    let result = btDevice.closeConnection()
    if result == kIOReturnSuccess {
      Log.bluetooth.notice("Disconnected from \(peripheral.name)")
      setConnectionState(.disconnected, for: peripheral.id)
    } else {
      Log.bluetooth.error("Failed to disconnect from \(peripheral.name). Error code: \(result)")
    }
  }

  func fetchConnectedPeripherals() {
    let runSnapshot: ([String]) -> Void = { [weak self] registeredIDs in
      guard let self = self else { return }
      self.bluetoothQueue.async {
        guard IOBluetoothHostController.default().powerState != kBluetoothHCIPowerStateOFF else {
          Log.bluetooth.notice("Bluetooth is turned off")
          return
        }

        guard let pairedDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
          Log.bluetooth.notice("No paired peripherals found")
          return
        }

        var paired: [BluetoothPeripheral] = []
        var connectedAddresses: Set<String> = []
        var classes: [String: UInt32] = [:]

        for device in pairedDevices {
          guard let address = device.addressString else { continue }
          if device.isConnected() {
            connectedAddresses.insert(address)
          }
          classes[address] = UInt32(device.classOfDevice)
          paired.append(
            BluetoothPeripheral(id: address, name: device.resolvedName)
          )
        }

        // Registered peripherals only. Every other connected Bluetooth device
        // (headphones, a game controller) may also publish a level no view
        // reads, and each one is another value that can change and make the
        // published dict unequal — i.e. an `objectWillChange` that re-renders
        // every observer for nothing.
        let battery = PeripheralBattery.levels(
          forAddresses: registeredIDs.filter { connectedAddresses.contains($0) })

        DispatchQueue.main.async {
          // Snapshot all paired devices; `availablePeripherals` filters out
          // registered ones at read time. Filtering here instead would mean
          // unregistering a peripheral can't immediately surface it under
          // "Available" until the next fetch (e.g. tab switch).
          // Assign only on change. The Peripherals tab polls this on a timer, so
          // an unconditional reassign would fire `objectWillChange` every tick
          // (needless re-renders, and it could dismiss an open type picker).
          if self.discoveredPeripherals != paired { self.discoveredPeripherals = paired }
          let mergedClasses = self.deviceClasses.merging(classes) { _, live in live }
          if self.deviceClasses != mergedClasses { self.deviceClasses = mergedClasses }
          if self.batteryLevels != battery { self.batteryLevels = battery }
          // Renaming a device in System Settings → Bluetooth should propagate
          // to our stored list (and thus the dropdown / Settings), so reconcile
          // registered names against the live ones we just read.
          self.refreshRegisteredNames(from: paired)
          for id in registeredIDs {
            let isConnected = connectedAddresses.contains(id)
            // Don't overwrite an in-flight .connecting/.releasing state with a
            // stale read. One exception: a `.connecting` row with no pair
            // pending and a live connection is a connect made behind our back
            // (System Settings, macOS auto-reconnect) — adopt it rather than
            // hold "Pairing…" until the watchdog fires.
            if self.connectionStates[id] == .releasing { continue }
            if self.connectionStates[id] == .connecting,
              self.pendingPairs[id] != nil || !isConnected
            {
              continue
            }
            if isConnected, self.hasActiveReleaseLease(id) {
              // Released on purpose; macOS re-grabbed the kept bond. Re-close
              // it and keep it disconnected so the peer can take it.
              if let device = IOBluetoothDevice(addressString: id) {
                self.enforceReleaseLease(for: device, address: id)
              }
              self.setConnectionState(.disconnected, for: id)
              continue
            }
            let newState: PeripheralConnectionState = isConnected ? .connected : .disconnected
            if self.connectionStates[id] != newState { self.setConnectionState(newState, for: id) }
            if isConnected {
              if self.disconnectObservers[id] == nil,
                let device = IOBluetoothDevice(addressString: id)
              {
                self.registerForDisconnect(device: device, address: id)
              }
              // It's back on its own (e.g. macOS reconnected a bonded device
              // on power-on, surfaced via the global connect observer). Adopt
              // it event-driven and stop watching, instead of waiting for the
              // next probe tick to notice.
              self.disarmReconnect(id, reason: "connected")
            }
          }
        }
      }
    }

    if Thread.isMainThread {
      runSnapshot(peripherals.map { $0.id })
    } else {
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        runSnapshot(self.peripherals.map { $0.id })
      }
    }
  }

  /// Updates the peripheral list with new data from sync
  /// - Parameter newPeripherals: Array of peripherals to update with
  /// Returns `false` when the list was rejected, so the sender can be told.
  @discardableResult
  func updatePeripherals(_ newPeripherals: [BluetoothPeripheral]) -> Bool {
    // Cap inbound list size; reject larger payloads outright.
    guard newPeripherals.count <= 64 else {
      Log.bluetooth.error("Rejecting peripheral sync: list exceeds cap of 64")
      return false
    }

    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in
        self?.updatePeripherals(newPeripherals)
      }
      return true
    }

    peripherals = newPeripherals
    return true
  }

  // MARK: - Pair Delegate & Connection Tracking

  @objc func devicePairingStarted(_ sender: Any!) {
    notePairingProgress(sender, "started")
  }

  @objc func devicePairingConnecting(_ sender: Any!) {
    notePairingProgress(sender, "connecting")
  }

  @objc func devicePairingConnected(_ sender: Any!) {
    notePairingProgress(sender, "connected")
  }

  @objc func deviceSimplePairingComplete(_ sender: Any!, status: BluetoothHCIEventStatus) {
    notePairingProgress(sender, "simple pairing complete (status \(status))")
  }

  /// Logs `step` and restarts the stall limit if `sender` is the running
  /// pairing.
  private func notePairingProgress(_ sender: Any!, _ step: String) {
    guard let pair = sender as? IOBluetoothDevicePair, let device = pair.device() else { return }
    let name = device.resolvedName
    guard let address = device.addressString else { return }
    Log.bluetooth.notice("Pairing progress for \(name) (\(address)): \(step)")
    DispatchQueue.main.async { [weak self] in
      guard let self = self, self.pendingPairs[address] === pair else { return }
      self.armPairStall(pair, for: address, name: name)
    }
  }

  /// `IOBluetoothDevicePairDelegate` callback. Open the actual connection here
  /// once pairing has actually completed (the pre-rewrite code called
  /// `openConnection()` synchronously after `start()` and lost the device).
  @objc func devicePairingFinished(_ sender: Any!, error: IOReturn) {
    guard let pair = sender as? IOBluetoothDevicePair,
      let device = pair.device(),
      let address = device.addressString
    else {
      return
    }

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      // Identity, not just address, decides staleness: the newest attempt may
      // not have installed its own pair yet (its preflight is still on the
      // Bluetooth queue, or its peer round trip is in flight), so reading the
      // address's *current* token here would let a stale pair inherit it.
      // The pair's own token travels in `pendingPairAttempts`.
      let isCurrentPair = self.pendingPairs[address] === pair
      let attempt = isCurrentPair ? self.pendingPairAttempts[address] : nil
      if isCurrentPair {
        self.pendingPairs.removeValue(forKey: address)
        self.pendingPairAttempts.removeValue(forKey: address)
      }

      guard error == kIOReturnSuccess else {
        // A superseded pair was already stopped when the newer attempt
        // replaced it; its failure is about an attempt whose outcome no
        // longer matters.
        guard isCurrentPair else { return }
        Log.bluetooth.error("Pairing failed for \(address): \(error)")
        let name = device.resolvedName
        if self.endCodeRequest(address) {
          self.disarmReconnect(address, reason: "code not entered")
          self.failConnectAttempt(
            id: address, name: name,
            inline: Self.codeNotEnteredInline,
            notifyBody: Self.codeNotEnteredBody(name),
            alwaysAnnounce: true,
            attempt: attempt
          )
          return
        }
        // Route through the shared helper so the delegate arm gets the same
        // semantics as every pre-flight failure: flag consumed atomically with
        // the watchdog cancel, inline error only for announced attempts (a
        // silent watcher/adoption retry must not strobe the row), and no
        // notification while a watcher retry is still pending.
        self.failConnectAttempt(
          id: address, name: name,
          inline: String(localized: "Pairing failed."),
          notifyBody: String(
            localized: "Couldn't pair \(name). Turn it off and on, then try again."),
          attempt: attempt
        )
        return
      }

      // Success is terminal-good whichever attempt produced it: the device
      // bonded, so open and adopt the connection even when this pair was
      // superseded or its watchdog fired a beat ago — dropping it would
      // leave the device bonded but unconnected and untracked.
      //
      // The bond exists again, so a failure from here on is a failure to
      // connect, not a pairing the user has to rebuild.
      Log.bluetooth.notice("Pairing finished for \(device.resolvedName) (\(address))")
      self.bondsAwaitingRepair.remove(address)
      let codeWasRequested = self.codeRequests.remove(address) != nil
      self.bluetoothQueue.async { [weak self] in
        guard let self = self else { return }
        var openResult = kIOReturnSuccess
        if !device.isConnected() {
          openResult = device.openConnection()
          if openResult != kIOReturnSuccess {
            Log.bluetooth.error("openConnection failed after pair: \(openResult)")
          }
        }
        let connected = device.isConnected()
        if codeWasRequested {
          DispatchQueue.main.async {
            if connected {
              PairingCodePanel.shared.showConnected(for: address)
            } else {
              PairingCodePanel.shared.close(for: address)
            }
          }
        }
        if connected {
          self.setConnectionState(.connected, for: address)
          self.registerForDisconnect(device: device, address: address)
        } else if let attempt {
          let name = device.resolvedName
          self.failConnectAttempt(
            id: address, name: name,
            inline: String(localized: "Couldn't connect."),
            notifyTitle: String(localized: "Couldn't Connect"),
            notifyBody:
              String(
                localized:
                  "Paired \(name), but it didn't connect. Turn it off and on, then try again."
              ),
            attempt: attempt
          )
        }
        // A superseded pair's open failure stays silent — the current
        // attempt is still driving this address and reports its own outcome.
      }
    }
  }

  @objc func devicePairingUserConfirmationRequest(
    _ sender: Any!,
    numericValue: BluetoothNumericValue
  ) {
    guard let pair = sender as? IOBluetoothDevicePair,
      let address = pair.device()?.addressString
    else {
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let initiated = self.pendingPairs[address] === pair
      Log.bluetooth.notice(
        "Bluetooth pairing confirmation for \(address) (\(numericValue)): "
          + (initiated ? "accept" : "refuse"))
      pair.replyUserConfirmation(initiated)
      if initiated {
        self.armPairStall(pair, for: address, name: pair.device()?.resolvedName ?? address)
      }
    }
  }

  @objc func devicePairingPINCodeRequest(_ sender: Any!) {
    guard let pair = sender as? IOBluetoothDevicePair,
      let device = pair.device(),
      let address = device.addressString
    else {
      return
    }
    let liveClass = device.classOfDevice
    let liveName = device.resolvedName
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      guard self.pendingPairs[address] === pair else {
        Log.bluetooth.notice("Ignoring Bluetooth PIN code request for \(address): not our pairing")
        return
      }
      if !self.pinPairingAddresses.contains(address) { self.pinPairingAddresses.insert(address) }
      let typed = self.pairsAsKeyboard(address, classOfDevice: liveClass)
      let pin = typed ? Self.typedPairingCode : Constants.fixedPINCode
      Log.bluetooth.notice(
        "Replying to Bluetooth PIN code request for \(address)"
          + (typed ? " (to be typed on the keyboard)" : ""))
      self.armPairStall(
        pair, for: address, name: pair.device()?.resolvedName ?? address,
        limit: Constants.pinEntryStallTimeout)
      var code = BluetoothPINCode()
      let digits = Array(pin.utf8)
      withUnsafeMutableBytes(of: &code.data) { raw in
        for (index, byte) in digits.enumerated() { raw[index] = byte }
      }
      pair.replyPINCode(digits.count, pinCode: &code)
      guard typed else { return }
      self.codeRequests.insert(address)
      let peripheral = self.peripherals.first { $0.id == address }
      PairingCodePanel.shared.show(
        for: address, name: peripheral?.name ?? liveName, code: pin
      ) { [weak self] in
        guard let peripheral else { return }
        self?.cancelConnect(peripheral)
      }
    }
  }

  /// Whether `id` is a keyboard that only pairs once a code is typed on it:
  /// it has asked for a PIN before, and it pairs as a keyboard. Main-only.
  func needsTypedCode(_ id: String) -> Bool {
    pinPairingAddresses.contains(id) && pairsAsKeyboard(id, classOfDevice: nil)
  }

  /// Whether `id` should be treated as a keyboard when it asks for a PIN: the
  /// user's type override if set, else its Class of Device (`live`, or the
  /// last one seen), else its name. Main-only.
  private func pairsAsKeyboard(_ id: String, classOfDevice live: UInt32?) -> Bool {
    if let override = typeOverrides[id] { return override == .keyboard }
    let cod = live.flatMap { $0 == 0 ? nil : $0 } ?? deviceClasses[id]
    if let cod, PeripheralType.hasKeys(classOfDevice: cod) { return true }
    let name = peripherals.first { $0.id == id }?.name ?? ""
    return PeripheralType.detect(name: name, classOfDevice: cod) == .keyboard
  }

  /// Ends `id`'s typed-code request and closes its panel, returning whether
  /// one was pending. Main-only.
  @discardableResult
  private func endCodeRequest(_ id: String) -> Bool {
    PairingCodePanel.shared.close(for: id)
    return codeRequests.remove(id) != nil
  }

  private static var codeNotEnteredInline: String { String(localized: "Code not entered.") }

  private static func codeNotEnteredBody(_ name: String) -> String {
    String(
      localized:
        "\(name) didn't get the code. Switch it again, then type \(typedPairingCode) and press Return when asked."
    )
  }

  /// Selector target for `IOBluetoothDevice.register(forDisconnectNotification:...)`.
  /// Signature must be `(IOBluetoothUserNotification, IOBluetoothDevice)`.
  @objc private func handlePeripheralDisconnected(
    _ notification: IOBluetoothUserNotification,
    fromDevice device: IOBluetoothDevice
  ) {
    notification.unregister()
    let address = device.addressString ?? ""
    DispatchQueue.main.async {
      self.disconnectObservers.removeValue(forKey: address)
      // Don't clobber an in-flight transient: a fresh `.connecting` attempt
      // from a pre-empt path, or a `.releasing` handoff whose own release
      // *caused* this disconnect (the send path resolves that row itself).
      guard self.connectionStates[address] != .connecting,
        self.connectionStates[address] != .releasing
      else { return }
      self.connectionStates[address] = .disconnected
      if self.hasActiveReleaseLease(address) {
        // Released on purpose and still inside the window — don't reclaim it;
        // the window keeps re-closing any macOS reconnect.
        return
      }
      if let releasedAt = self.intentionalReleases.removeValue(forKey: address),
        Date().timeIntervalSince(releasedAt) < Constants.intentionalReleaseGrace
      {
        // We let this one go on purpose (handoff / sleep) — don't reclaim it.
        // A flag older than the grace window is stale (its own disconnect
        // never arrived); we've cleared it above and fall through to treat
        // this as a genuine drop.
        return
      }
      // Genuine drop of a peripheral that should be on this Mac: start trying
      // to get it back. `armReconnect` no-ops when the feature is off or the
      // peripheral isn't registered to us.
      self.armReconnect(address)
      if self.isBluetoothOn { self.noteReconnectNeedsUser(address) }
    }
  }

  private func registerForDisconnect(device: IOBluetoothDevice, address: String) {
    guard
      let observer = device.register(
        forDisconnectNotification: self,
        selector: #selector(handlePeripheralDisconnected(_:fromDevice:))
      )
    else {
      return
    }
    DispatchQueue.main.async {
      self.disconnectObservers[address]?.unregister()
      self.disconnectObservers[address] = observer
    }
  }

  private func setConnectionState(_ state: PeripheralConnectionState, for id: String) {
    let apply: () -> Void = { [weak self] in
      guard let self = self else { return }
      self.connectionStates[id] = state
      // A fresh attempt (.connecting) or a success (.connected) clears any prior
      // inline error; a failure that ends in .disconnected keeps it on screen.
      if state != .disconnected { self.clearPeripheralError(id) }
      if state == .connected {
        self.bondsAwaitingRepair.remove(id)
        NotificationManager.removeNotification(identifier: "pair-failed-\(id)")
        NotificationManager.removeNotification(identifier: "pair-timeout-\(id)")
        NotificationManager.removeNotification(identifier: "take-failed-\(id)")
        self.completeConnectResultWaiters(for: id, success: true)
      } else if state == .disconnected {
        self.completeConnectResultWaiters(for: id, success: false)
      }
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  private func addConnectResultWaiter(
    for id: String,
    _ completion: @escaping (Bool) -> Void
  ) {
    let apply: () -> Void = { [weak self] in
      self?.connectResultWaiters[id, default: []].append(completion)
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  private func completeConnectResultWaiters(for id: String, success: Bool) {
    guard let waiters = connectResultWaiters.removeValue(forKey: id) else { return }
    for waiter in waiters { waiter(success) }
  }

  /// Drops one address's attempt-tracking state — the pending pair
  /// (stopped), its watchdog, and the announce flag — returning whether the
  /// consumed flag said to announce. Shared by every terminal arm of an
  /// attempt (failure, timeout, cancel) so the per-attempt maps can't drift
  /// out of lockstep. Main-only.
  @discardableResult
  private func tearDownPairAttempt(for id: String) -> Bool {
    endCodeRequest(id)
    queuedPairs.removeAll { $0.peripheral.id == id }
    if let pair = pendingPairs[id] { stopPair(pair) }
    pendingPairs.removeValue(forKey: id)
    pendingPairAttempts.removeValue(forKey: id)
    pairTimers[id]?.cancel()
    pairTimers.removeValue(forKey: id)
    return pairTimeoutShouldAnnounce.removeValue(forKey: id) ?? false
  }

  /// Terminal failure of a connect attempt before (or without) the pairing
  /// delegate ever firing: cancel the attempt's watchdog, surface the error,
  /// and land on `.disconnected` (which also fails any completion waiters).
  /// Interactive attempts get the inline row error plus — unless `notify` is
  /// false or an auto-reconnect watcher retry is pending for this peripheral
  /// — a notification; watcher retries (announce == false) stay fully
  /// silent, as before, so a 5s-cadence probe against a stuck device doesn't
  /// strobe the dropdown. Reuses the delegate arm's `pair-failed-…`
  /// identifier so an early and a late failure of one attempt replace each
  /// other instead of stacking. The previous behavior — `print` and fall to
  /// `.disconnected` — left an interactive "Take" that failed
  /// synchronously (pair start error, out of range, discarded
  /// `openConnection` result) looking like nothing happened: the watchdog
  /// no-ops once the state has left `.connecting`, so not even the timeout
  /// notification compensated.
  ///
  /// `attempt` is the caller's token from `beginConnectAttempt`; a failure
  /// whose attempt has been superseded no-ops entirely — the address's
  /// watchdog, announce flag, waiters and state now describe the newer
  /// attempt. `nil` skips the check (no caller passes it today; it exists so
  /// the guard is a choice, not an accident).
  private func failConnectAttempt(
    id: String, name: String, inline: String,
    notifyTitle: String = String(localized: "Pairing Failed"), notifyBody: String,
    notify: Bool = true, suggestPowerCycle: Bool = false,
    alwaysAnnounce: Bool = false,
    attempt: UInt64?
  ) {
    DispatchQueue.main.async {
      if let attempt, !self.isCurrentAttempt(attempt, for: id) { return }
      if self.isBluetoothOn { self.noteReconnectNeedsUser(id) }
      // A missing flag means the watchdog already consumed it — the timeout
      // was reported (or deliberately silenced) for this same attempt, so a
      // late-arriving failure must not stack a second announcement on top,
      // and a silent watcher retry must stay silent. Every attempt sets the
      // flag up front in `schedulePairWatchdog`, so absent-because-never-set
      // can't happen.
      let announce = self.tearDownPairAttempt(for: id)
      // An attempt that tore the local bond down and then failed leaves the
      // peripheral paired to nothing, which no retry cadence can undo on the
      // user's behalf — so it is surfaced even where a plain failure stays
      // quiet.
      let bondWasReset = self.consumeBondAwaitingRepair(id)
      self.setConnectionState(.disconnected, for: id)
      guard announce || bondWasReset || alwaysAnnounce else { return }
      self.setPeripheralError(bondWasReset ? String(localized: "Pairing reset.") : inline, for: id)
      guard notify else { return }
      NotificationManager.showNotification(
        title: bondWasReset ? String(localized: "Pairing Was Reset") : notifyTitle,
        body: bondWasReset
          ? Self.bondResetBody(name)
          : self.retryNote(notifyBody, for: id, suggestPowerCycle: suggestPowerCycle),
        identifier: "pair-failed-\(id)"
      )
    }
  }

  /// Body for the one failure the user has to act on themselves: the local
  /// bond was torn down for a re-pair that then didn't happen.
  private static func bondResetBody(_ name: String) -> String {
    String(
      localized:
        "Couldn't re-pair \(name). Turn it off and on; if it still won't connect, pair it again in System Settings → Bluetooth.",
      comment: "System Settings → Bluetooth is a macOS UI name"
    )
  }

  /// Mints the token identifying one connect attempt and records it as `id`'s
  /// current one, atomically under `attemptTokenLock` — the counter is
  /// monotonic, so the newest mint always wins and every reader (main or the
  /// Bluetooth queue) sees it immediately.
  private func beginConnectAttempt(for id: String) -> UInt64 {
    attemptTokenLock.lock()
    defer { attemptTokenLock.unlock() }
    connectAttemptCounter += 1
    let token = connectAttemptCounter
    connectAttemptTokens[id] = token
    return token
  }

  /// Whether `token` is still the newest connect attempt for `id`.
  private func isCurrentAttempt(_ token: UInt64, for id: String) -> Bool {
    attemptTokenLock.lock()
    defer { attemptTokenLock.unlock() }
    return connectAttemptTokens[id] == token
  }

  /// Main-only; pairs with the increment in `takePeripheralFromPeer`.
  private func endTakeRelease(_ id: String) {
    guard let count = takeReleasesInFlight[id] else { return }
    if count <= 1 {
      takeReleasesInFlight.removeValue(forKey: id)
    } else {
      takeReleasesInFlight[id] = count - 1
    }
  }

  /// Set the inline error for a peripheral, and fade it after 5s so it doesn't
  /// linger on the row. `setConnectionState` clears it sooner on a new attempt.
  private func setPeripheralError(_ message: String, for id: String) {
    let apply: () -> Void = { [weak self] in
      guard let self = self else { return }
      self.peripheralOperationError[id] = message
      self.peripheralErrorTimers[id]?.cancel()
      let timer = DispatchSource.makeTimerSource(queue: .main)
      timer.schedule(deadline: .now() + 5)
      timer.setEventHandler { [weak self] in self?.clearPeripheralError(id) }
      timer.resume()
      self.peripheralErrorTimers[id] = timer
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  /// Clear a peripheral's inline error and cancel its fade timer (main thread).
  private func clearPeripheralError(_ id: String) {
    peripheralErrorTimers[id]?.cancel()
    peripheralErrorTimers[id] = nil
    peripheralOperationError[id] = nil
  }

  // MARK: - Pair Watchdog

  /// Schedules a watchdog that flips the peripheral back to `.disconnected`
  /// if `devicePairingFinished` hasn't fired within `Constants.pairTimeout`.
  /// We don't explicitly cancel from the success path — the handler no-ops
  /// once the state has moved on; failure paths cancel explicitly via
  /// `failConnectAttempt`.
  private func schedulePairWatchdog(
    for peripheral: BluetoothPeripheral, announceTimeout: Bool, attempt: UInt64
  ) {
    let address = peripheral.id
    let name = peripheral.name
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.pairTimers[address]?.cancel()
      self.pairTimeoutShouldAnnounce[address] = announceTimeout
      let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
      timer.schedule(deadline: .now() + Constants.pairTimeout)
      timer.setEventHandler { [weak self] in
        self?.handlePairTimeout(
          address: address, name: name, attempt: attempt,
          reason: "Connecting \(name) (\(address)) timed out after \(Int(Constants.pairTimeout))s")
      }
      timer.resume()
      self.pairTimers[address] = timer
    }
  }

  private func handlePairTimeout(
    address: String, name: String, attempt: UInt64, reason: String
  ) {
    // Timer fires on the main queue.
    // A superseded attempt's watchdog was cancelled when the newer attempt
    // re-armed it, but a fire already in flight can still land here — it
    // must not stop the newer attempt's pair or consume its flag.
    guard isCurrentAttempt(attempt, for: address) else { return }
    guard connectionStates[address] == .connecting else {
      tearDownPairAttempt(for: address)
      return
    }
    Log.bluetooth.error(reason)
    // The attempt is over; supersede it so a Bluetooth-queue block still
    // queued behind a blocking open can't start a pair with no watchdog.
    _ = beginConnectAttempt(for: address)
    noteReconnectNeedsUser(address)
    // The teardown's `?? false` matters here for the same reason as in
    // `failConnectAttempt`: an absent flag means another failure path already
    // consumed it — atomically with cancelling this timer — so a straggling
    // timeout must stay quiet.
    let codeWasRequested = codeRequests.contains(address)
    let announce = tearDownPairAttempt(for: address)
    // Same reasoning as `failConnectAttempt`: a timeout on an attempt that
    // already tore the local bond down is the user's to repair, so it carries
    // through the silent gates below.
    let bondWasReset = consumeBondAwaitingRepair(address)
    setConnectionState(.disconnected, for: address)
    if codeWasRequested {
      disarmReconnect(address, reason: "code not entered")
      setPeripheralError(Self.codeNotEnteredInline, for: address)
      NotificationManager.showNotification(
        title: String(localized: "Pairing Failed"),
        body: Self.codeNotEnteredBody(name),
        identifier: "pair-failed-\(address)"
      )
      return
    }
    // A silent watcher retry just tries again on the next probe; only
    // interactive connects surface the timeout to the user.
    guard announce || bondWasReset else { return }
    // Inline first, like every other announced failure — the notification
    // below may be denied, and without this the row just quietly unsticks
    // as if nothing was ever tried.
    setPeripheralError(
      bondWasReset ? String(localized: "Pairing reset.") : String(localized: "Pairing timed out."),
      for: address)
    NotificationManager.showNotification(
      title: bondWasReset
        ? String(localized: "Pairing Was Reset") : String(localized: "Pairing Timed Out"),
      body: bondWasReset
        ? Self.bondResetBody(name)
        : retryNote(
          String(
            localized:
              "Couldn't pair \(name) in time. It may be off, out of range, or connected to your other Mac."
          ), for: address, suggestPowerCycle: true),
      identifier: bondWasReset ? "pair-failed-\(address)" : "pair-timeout-\(address)"
    )
  }

  // MARK: - Auto-Reconnect Watcher

  /// Arm the watcher in *adoption* mode for every registered peripheral not
  /// currently connected to this Mac. Called when the peer stops being part
  /// of the picture: this Mac just woke (the peer may have slept while we
  /// did), or the reachability poll watched the peer drop off the network.
  /// Arming broadly is safe because adoption only ever takes from a provably
  /// absent peer (see `continueAdoption`): entries against a live peer stand
  /// down on their first answered probe, and `armReconnect` never downgrades
  /// an existing reclaim entry to an adoption.
  func armAdoptionOfUnheldPeripherals() {
    // Main-only state; called from the reachability poll's completion too.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.armAdoptionOfUnheldPeripherals() }
      return
    }
    guard autoReconnect else { return }
    for peripheral in peripherals where connectionState(for: peripheral.id) == .disconnected {
      armReconnect(peripheral.id, adoption: true)
    }
  }

  /// Arm the watcher for `id`: it'll be probed on the probe cadence and
  /// reclaimed once it's back in range and the peer isn't using it. No-op when
  /// the feature is off or the peripheral isn't registered to us. Preserves the
  /// original arm time on re-arm so the `reconnectMaxWindow` bound counts from
  /// the first drop. `adoption` marks the polite no-prior-claim flavour; it
  /// only applies to a *fresh* arm — re-arming an existing reclaim as an
  /// adoption keeps the reclaim, while an explicit (non-adoption) re-arm
  /// upgrades an adoption to a full reclaim.
  private func armReconnect(_ id: String, adoption: Bool = false) {
    // The watcher dictionaries/sets and timer are main-only, but deliberate
    // releases (`unregisterFromPC` during a handoff) reach the watcher from the
    // outgoing-connection queue — hop to main so we never mutate this state
    // concurrently with `reconnectTick` / `handlePeripheralDisconnected`.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.armReconnect(id, adoption: adoption) }
      return
    }
    guard autoReconnect, peripherals.contains(where: { $0.id == id }) else { return }
    if reconnectWatchlist[id] == nil {
      reconnectWatchlist[id] = Date()
      reconnectNeedsUser.remove(id)
      if adoption { adoptionProgress[id] = AdoptionProgress() }
      Log.bluetooth.notice("Auto-reconnect: watching \(id)\(adoption ? " (adoption)" : "")")
      // If the timer is mid-interval, pull the next probe forward so this
      // newcomer is checked promptly rather than waiting out the rest of the
      // current interval.
      reconnectTimer?.schedule(deadline: .now(), leeway: Constants.reconnectProbeLeeway)
    } else if !adoption {
      // An explicit claim (genuine drop, failed handoff, wake reclaim) on an
      // entry armed as adoption upgrades it: from here on, a live peer
      // answering "not holding" no longer stands the watcher down.
      adoptionProgress.removeValue(forKey: id)
      reconnectNeedsUser.remove(id)
    }
    refreshAwaitingReconnect()
    startReconnectTimerIfNeeded()
  }

  /// Arm the auto-reconnect watcher for `id` as a *reclaim* (prior claim) —
  /// the same retry/rollback safety net `takePeripheralFromPeer` arms
  /// internally. Exposed for `AppDelegate`'s full-set takeover, which drives
  /// the status-bar transfer icon itself and so can't route through
  /// `takePeripheralFromPeer`. A reclaim is HOLDS_ONE-gated (it never grabs a
  /// peripheral the peer confirms it's holding) and retries for the full
  /// `reconnectMaxWindow`, so a device stuck in the bonded-but-not-connected
  /// state comes back the moment the user power-cycles it.
  func armReconnectForTakeover(_ id: String, peerMayStillBeReleasing: Bool = false) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.armReconnectForTakeover(id, peerMayStillBeReleasing: peerMayStillBeReleasing)
      }
      return
    }
    armTakeReconnect(id, peerMayStillBeReleasing: peerMayStillBeReleasing)
  }

  /// Whether a take that can't ask the peer keeps retrying: only with no other
  /// Mac set up, or a trusted one that's unreachable.
  static func retriesWithoutPeer(_ blocker: SwitchBlocker?) -> Bool {
    switch blocker {
    case .noOtherMac?, .unreachable?: return true
    case .notPaired?, .pendingTrust?, nil: return false
    }
  }

  /// `armReconnect` for an attempt the user started, restarting its
  /// `reconnectMaxWindow`; see `takeArmed`.
  /// `peerMayStillBeReleasing`: the peer may still be letting go (its release
  /// failed, or it just sent the peripheral here), so keep watching through
  /// its "holding" answers for `Constants.peerReleaseGrace`. With
  /// auto-reconnect off there is no watcher, so `pollPeerRelease` stands in
  /// for it over the same window.
  private func armTakeReconnect(_ id: String, peerMayStillBeReleasing: Bool = false) {
    armReconnect(id)
    let deadline = Date().addingTimeInterval(Constants.peerReleaseGrace)
    guard reconnectWatchlist[id] != nil else {
      if peerMayStillBeReleasing {
        peerReleaseDeadlines[id] = deadline
        pollPeerRelease(id, deadline: deadline)
      }
      return
    }
    reconnectWatchlist[id] = Date()
    takeArmed.insert(id)
    if peerMayStillBeReleasing { peerReleaseDeadlines[id] = deadline }
  }

  /// Watcher-less `peerReleaseGrace`: ask the peer (`HOLDS_ONE`) every probe
  /// interval until `deadline`, and connect once it answers an explicit "not
  /// holding". `peerReleaseDeadlines[id]` must still equal `deadline`, so a
  /// newer arm or a `disarmReconnect` ends an older poll. Main-only.
  private func pollPeerRelease(_ id: String, deadline: Date) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Constants.reconnectProbeInterval) {
      [weak self] in
      guard let self, self.peerReleaseDeadlines[id] == deadline else { return }
      guard self.reconnectWatchlist[id] == nil,
        !self.isFullSetSwitchPending,
        self.connectionState(for: id) == .disconnected,
        let peripheral = self.peripherals.first(where: { $0.id == id }),
        PairingStore.shared.isPaired,
        let device = NetworkDeviceStore.shared.networkDevices.first,
        device.pendingFingerprint == nil
      else { return }
      NetworkDeviceStore.shared.executeHoldsOne(address: id, on: device) { [weak self] result in
        DispatchQueue.main.async {
          guard let self, self.peerReleaseDeadlines[id] == deadline else { return }
          if case .failure(.remoteOperationFailed) = result {
            self.peerReleaseDeadlines.removeValue(forKey: id)
            guard !self.isFullSetSwitchPending, self.connectionState(for: id) == .disconnected
            else { return }
            Log.bluetooth.notice("\(device.name) released \(peripheral.name); connecting it")
            self.connectPeripheral(peripheral)
            return
          }
          guard Date() < deadline else {
            self.peerReleaseDeadlines.removeValue(forKey: id)
            Log.bluetooth.notice(
              "\(peripheral.name) still on \(device.name) after the release grace; leaving it")
            return
          }
          self.pollPeerRelease(id, deadline: deadline)
        }
      }
    }
  }

  private static var retryMinutes: Int { Int(Constants.reconnectMaxWindow / 60) }

  /// Tells the user a failure isn't final while the watcher still has `id`.
  /// `suggestPowerCycle` adds the off-and-on advice, for a body without it.
  private func retryNote(_ body: String, for id: String, suggestPowerCycle: Bool = false)
    -> String
  {
    guard reconnectWatchlist[id] != nil else { return body }
    guard suggestPowerCycle else {
      return String(
        localized: "\(body) Magic Switch keeps trying for up to \(Self.retryMinutes) minutes.")
    }
    return String(
      localized:
        "\(body) Switch it off and on: Magic Switch keeps trying for up to \(Self.retryMinutes) minutes."
    )
  }

  private func noteReconnectNeedsUser(_ id: String) {
    reconnectNeedsUser.insert(id)
    refreshAwaitingReconnect()
  }

  private func refreshAwaitingReconnect() {
    let ids = Set(reconnectWatchlist.keys).subtracting(adoptionProgress.keys)
      .intersection(reconnectNeedsUser)
    if ids != awaitingReconnect { awaitingReconnect = ids }
  }

  /// Stop watching `id` — it connected, moved to the peer, was removed, or
  /// timed out. Tears the timer down once nothing is left to watch. Callers
  /// that log their own reason omit `reason`.
  private func disarmReconnect(_ id: String, reason: String? = nil) {
    // Main-only state; see `armReconnect`.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.disarmReconnect(id, reason: reason) }
      return
    }
    reconnectInFlight.remove(id)
    adoptionProgress.removeValue(forKey: id)
    takeArmed.remove(id)
    peerReleaseDeadlines.removeValue(forKey: id)
    reconnectNeedsUser.remove(id)
    guard reconnectWatchlist.removeValue(forKey: id) != nil else { return }
    refreshAwaitingReconnect()
    if let reason { Log.bluetooth.notice("Auto-reconnect: stopped watching \(id) (\(reason))") }
    if reconnectWatchlist.isEmpty { stopReconnectTimer() }
  }

  /// Note that `id` is being released on purpose, so the disconnect
  /// notification that follows doesn't re-arm the watcher. Consumed by
  /// `handlePeripheralDisconnected`.
  private func noteIntentionalRelease(_ id: String) {
    // Main-only state; see `armReconnect`.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.noteIntentionalRelease(id) }
      return
    }
    intentionalReleases[id] = Date()
  }

  /// Undo a `noteIntentionalRelease` when the release didn't actually happen
  /// (e.g. `closeConnection` failed), so a stale flag can't suppress the
  /// reconnect of a later genuine drop.
  private func clearIntentionalRelease(_ id: String) {
    // Main-only state; see `armReconnect`.
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.clearIntentionalRelease(id) }
      return
    }
    intentionalReleases.removeValue(forKey: id)
  }

  /// Open `id`'s release window and arm its expiry. Main-only.
  private func beginReleaseLease(_ id: String) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.beginReleaseLease(id) }
      return
    }
    let expiry = Date().addingTimeInterval(Constants.handoffReleaseLease)
    releaseLeases[id] = expiry
    releaseLeaseTimers[id]?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + Constants.handoffReleaseLease)
    timer.setEventHandler { [weak self] in self?.expireReleaseLease(id, expectedExpiry: expiry) }
    timer.resume()
    releaseLeaseTimers[id] = timer
  }

  /// Whether `id` is still inside its release window. Main-only.
  private func hasActiveReleaseLease(_ id: String) -> Bool {
    guard let expiry = releaseLeases[id] else { return false }
    guard expiry > Date() else {
      expireReleaseLease(id, expectedExpiry: expiry)
      return false
    }
    return true
  }

  /// End `id`'s release window — on a deliberate re-acquire, or on wake. Main-only.
  private func clearReleaseLease(_ id: String) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.clearReleaseLease(id) }
      return
    }
    releaseLeases.removeValue(forKey: id)
    releaseLeaseTimers.removeValue(forKey: id)?.cancel()
  }

  private func expireReleaseLease(_ id: String, expectedExpiry: Date) {
    guard let expiry = releaseLeases[id], expiry == expectedExpiry else { return }
    releaseLeases.removeValue(forKey: id)
    releaseLeaseTimers.removeValue(forKey: id)?.cancel()
  }

  /// macOS reconnected a device we just released without unpairing it; close
  /// it again so it stays free for the peer, without touching its pairing. The
  /// close runs on `bluetoothQueue`; the row is marked disconnected only if the
  /// window is still active (a deliberate re-acquire clears it first).
  private func enforceReleaseLease(for device: IOBluetoothDevice, address: String) {
    bluetoothQueue.async { [weak self] in
      guard let self = self, device.isConnected() else { return }
      let result = device.closeConnection()
      DispatchQueue.main.async {
        guard self.hasActiveReleaseLease(address) else { return }
        if result == kIOReturnSuccess || !device.isConnected() {
          Log.bluetooth.notice("Release window: re-closed \(address) after a system reconnect")
          self.markDisconnectedAfterRelease(address)
        } else {
          Log.bluetooth.error("Release window couldn't re-close \(address): \(result)")
        }
      }
    }
  }

  private func startReconnectTimerIfNeeded() {
    guard reconnectTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    // Fire immediately, then re-arm one-shot after each pass (see
    // `scheduleNextReconnectTick`). The immediate first tick keeps wake-time
    // reclaim and manual power-cycle recovery prompt.
    timer.schedule(deadline: .now(), leeway: Constants.reconnectProbeLeeway)
    timer.setEventHandler { [weak self] in
      guard let self = self else { return }
      self.reconnectTick()
      self.scheduleNextReconnectTick()
    }
    timer.resume()
    reconnectTimer = timer
  }

  /// Re-arm the (one-shot) probe timer for the next pass at the constant probe
  /// cadence. No-op when `reconnectTick` already tore the timer down (watchlist
  /// emptied / feature off).
  private func scheduleNextReconnectTick() {
    guard let timer = reconnectTimer else { return }
    timer.schedule(
      deadline: .now() + Constants.reconnectProbeInterval,
      leeway: Constants.reconnectProbeLeeway)
  }

  private func stopReconnectTimer() {
    reconnectTimer?.cancel()
    reconnectTimer = nil
  }

  /// One probe pass over the watchlist (runs on main). Drops entries that are
  /// connected, no longer ours, or past the window; otherwise probes whether
  /// the device is back and, if so, reclaims it. Iterates a snapshot because
  /// `disarmReconnect` mutates `reconnectWatchlist`.
  private func reconnectTick() {
    guard !isFullSetSwitchPending else { return }
    guard autoReconnect else {
      // Toggled off mid-flight — stand down.
      Log.bluetooth.notice("Auto-reconnect: turned off; stopped watching")
      reconnectWatchlist.removeAll()
      reconnectInFlight.removeAll()
      adoptionProgress.removeAll()
      takeArmed.removeAll()
      reconnectNeedsUser.removeAll()
      refreshAwaitingReconnect()
      stopReconnectTimer()
      return
    }
    let now = Date()
    var absent: [BluetoothPeripheral] = []
    for (id, armedAt) in reconnectWatchlist {
      if reconnectInFlight.contains(id) { continue }
      if hasActiveReleaseLease(id) { continue }
      guard let peripheral = peripherals.first(where: { $0.id == id }) else {
        disarmReconnect(id, reason: "no longer registered")
        continue
      }
      if now.timeIntervalSince(armedAt) > Constants.reconnectMaxWindow {
        Log.bluetooth.notice("Auto-reconnect: giving up on \(peripheral.name)")
        if takeArmed.contains(id),
          !wasAsleep(at: armedAt.addingTimeInterval(Constants.reconnectMaxWindow)), isBluetoothOn
        {
          NotificationManager.showNotification(
            title: String(localized: "Couldn't Connect"),
            body: String(
              localized:
                "Magic Switch stopped trying to connect \(peripheral.name) after \(Self.retryMinutes) minutes. Switch it off and on, then click it in the menu."
            ),
            identifier: "pair-failed-\(id)"
          )
        }
        disarmReconnect(id)
        continue
      }
      switch connectionState(for: id) {
      case .connected:
        disarmReconnect(id, reason: "connected")
      case .connecting, .releasing:
        continue  // an attempt / handoff is already in flight
      case .disconnected:
        absent.append(peripheral)
      }
    }
    guard !absent.isEmpty, !isProbingPresence else { return }
    isProbingPresence = true
    reconnectInFlight.formUnion(absent.map(\.id))
    probeAndReclaim(absent[...])
  }

  /// Checks live IOBluetooth state for each of `peripherals` off the main
  /// queue, one at a time. One that's already connected is adopted; one that
  /// answers a page goes to `reclaimIfPeerIsFree`, which consults the peer
  /// (`HOLDS_ONE`) before reclaiming — a local pairing record outlives the
  /// handoff that gave the device away, so being paired here does not mean
  /// the peer isn't actively using it. The caller marks the ids in-flight so
  /// overlapping ticks skip them until each resolves.
  ///
  /// The next page is queued only once the previous one has returned, behind
  /// whatever reached `bluetoothQueue` meanwhile, so a `HOLDS_ONE` reply (the
  /// peer reads one that misses its 5s timeout as "not holding") or a
  /// switch's status check waits out at most one `presencePageTimeout`,
  /// however many peripherals are watched.
  private func probeAndReclaim(_ peripherals: ArraySlice<BluetoothPeripheral>) {
    guard let peripheral = peripherals.first else {
      isProbingPresence = false
      return
    }
    let id = peripheral.id
    guard isAwaitingReclaim(id) else {
      reconnectInFlight.remove(id)
      probeAndReclaim(peripherals.dropFirst())
      return
    }
    bluetoothQueue.async { [weak self] in
      guard let self = self else { return }
      var alreadyConnected = false
      var present = false
      if IOBluetoothHostController.default().powerState != kBluetoothHCIPowerStateOFF,
        let device = IOBluetoothDevice(addressString: id)
      {
        alreadyConnected = device.isConnected()
        present = alreadyConnected || self.answersPage(device)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        defer { self.probeAndReclaim(peripherals.dropFirst()) }
        // Bail if it left the watchlist or changed state while we probed.
        guard self.isAwaitingReclaim(id) else {
          self.reconnectInFlight.remove(id)
          return
        }
        if alreadyConnected {
          // It came back on its own (e.g. macOS reconnected a bonded device
          // on wake) — record it and stop; no need to re-pair. The genuine
          // drop unregistered the old disconnect observer, so re-register one
          // here, otherwise the *next* drop wouldn't re-arm the watcher.
          self.reconnectInFlight.remove(id)
          self.setConnectionState(.connected, for: id)
          if self.disconnectObservers[id] == nil,
            let device = IOBluetoothDevice(addressString: id)
          {
            self.registerForDisconnect(device: device, address: id)
          }
          self.disarmReconnect(id, reason: "already connected")
          return
        }
        guard present else {
          // Still gone — wait for the next tick.
          self.reconnectInFlight.remove(id)
          return
        }
        self.reclaimIfPeerIsFree(peripheral)
      }
    }
  }

  /// Whether the watcher still acts on `id`: watched, idle, and not reserved
  /// by a pending full-set switch. Main-only.
  private func isAwaitingReclaim(_ id: String) -> Bool {
    reconnectWatchlist[id] != nil && !isFullSetSwitchPending
      && connectionState(for: id) == .disconnected
  }

  /// Whether `device` answers a page within `Constants.presencePageTimeout`.
  /// Blocks; call on `bluetoothQueue`.
  private func answersPage(_ device: IOBluetoothDevice) -> Bool {
    device.remoteNameRequest(nil, withPageTimeout: Constants.presencePageTimeout)
      == kIOReturnSuccess
  }

  /// `peripheral` answered a page. Ask the peer (read-only `HOLDS_ONE`)
  /// whether it's using it: if so, stop watching (it's legitimately theirs);
  /// otherwise — peer says no, or is unreachable — reconnect locally. This is
  /// the same guard the wake-reclaim uses: we never yank a peripheral the
  /// peer is actively using, and we never tell the peer to disconnect.
  private func reclaimIfPeerIsFree(_ peripheral: BluetoothPeripheral) {
    let id = peripheral.id
    guard PairingStore.shared.isPaired,
      let device = NetworkDeviceStore.shared.networkDevices.first,
      device.pendingFingerprint == nil
    else {
      reconnectInFlight.remove(id)
      if adoptionProgress[id] != nil {
        // No trusted peer to consult and no prior claim on the peripheral —
        // stand down rather than grab one whose holder we can't even ask.
        disarmReconnect(id, reason: "no trusted peer")
        return
      }
      // No trusted peer to consult — none registered, or one flagged as a
      // TOFU identity mismatch. Either way it's ours; reclaim locally rather
      // than auto-probing an untrusted peer with our now-stale key.
      connectPeripheral(
        peripheral,
        announcePairTimeout: false,
        completion: nil
      )
      return
    }
    NetworkDeviceStore.shared.executeHoldsOne(address: id, on: device) { [weak self] result in
      // `executeHoldsOne`'s completion fires on the connection queue, not
      // main — hop back before touching watcher state.
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.reconnectInFlight.remove(id)
        switch result {
        case .success:
          if let deadline = self.peerReleaseDeadlines[id], Date() < deadline {
            Log.bluetooth.notice(
              "Auto-reconnect: \(peripheral.name) still on \(device.name); waiting for its release")
            return
          }
          // Peer is actively holding it — leave it there.
          Log.bluetooth.notice(
            "Auto-reconnect: \(peripheral.name) held by \(device.name); leaving it")
          self.disarmReconnect(id)
        case .failure(let failure):
          guard self.reconnectWatchlist[id] != nil,
            !self.isFullSetSwitchPending,
            self.connectionState(for: id) == .disconnected
          else { return }
          if let deadline = self.peerReleaseDeadlines[id], Date() < deadline {
            guard case .remoteOperationFailed = failure else {
              Log.bluetooth.notice(
                "Auto-reconnect: couldn't ask \(device.name) about \(peripheral.name); waiting for its release"
              )
              return
            }
          }
          if self.adoptionProgress[id] != nil {
            self.continueAdoption(of: peripheral, after: failure)
            return
          }
          Log.bluetooth.notice("Auto-reconnect: reclaiming \(peripheral.name)")
          self.connectPeripheral(
            peripheral,
            announcePairTimeout: false,
            completion: nil
          )
        }
      }
    }
  }

  /// Adoption-flavoured continuation of `reclaimIfPeerIsFree`'s failure arm
  /// (runs on main). A reclaim takes the peripheral on *any* `HOLDS_ONE`
  /// failure; an adoption — no prior claim — takes it only once the peer is
  /// provably absent: unreachable at the connect layer for
  /// `adoptionRequiredAbsentStreak` consecutive probes. A peer that answers
  /// at all — an explicit "not holding" (`.remoteOperationFailed`) included — outranks
  /// us, so stand down and leave the move to its reclaim or to the user.
  /// Pair attempts are capped: a free peripheral pairs on the first try, so
  /// repeated failures mean it's busy with a peer we can't reach.
  private func continueAdoption(of peripheral: BluetoothPeripheral, after failure: OutgoingFailure)
  {
    let id = peripheral.id
    guard var progress = adoptionProgress[id] else { return }
    switch failure {
    case .connectionFailed, .connectTimeout:
      progress.peerAbsentStreak += 1
    default:
      // The peer's machine accepted the TCP connection even though the probe
      // failed past that point — that's a live peer, not an absent one.
      Log.bluetooth.notice("Adoption: \(peripheral.name) — peer is up; standing down")
      disarmReconnect(id)
      return
    }
    guard progress.peerAbsentStreak >= Constants.adoptionRequiredAbsentStreak else {
      adoptionProgress[id] = progress
      return
    }
    guard progress.pairAttempts < Constants.adoptionMaxPairAttempts else {
      Log.bluetooth.notice(
        "Adoption: giving up on \(peripheral.name) after \(progress.pairAttempts) pair attempts")
      disarmReconnect(id)
      return
    }
    progress.pairAttempts += 1
    adoptionProgress[id] = progress
    Log.bluetooth.notice("Adoption: taking \(peripheral.name) (attempt \(progress.pairAttempts))")
    // Adoption is a take-from-peer grab (the peer vanished), so a refused
    // bonded open escalates to a bond refresh like the other take-from-peer
    // callers — otherwise a peripheral stuck at `paired=true` with
    // `openConnection()` failing never comes over.
    // Stays silent (`announcePairTimeout: false`): this is a background retry.
    connectPeripheral(
      peripheral,
      announcePairTimeout: false,
      refreshStaleBondOnFailedOpen: true,
      completion: nil
    )
  }

  // MARK: - Private Methods

  /// Reconcile registered peripheral names against the live paired-device list,
  /// so a rename in System Settings → Bluetooth shows up in our stored list.
  /// Only rewrites a name that actually changed to a non-empty live value, and
  /// leaves alone peripherals not currently paired here (e.g. handed to the
  /// peer). Runs on main; assigning `peripherals` saves and re-renders.
  private func refreshRegisteredNames(from liveDevices: [BluetoothPeripheral]) {
    let liveNames = Dictionary(liveDevices.map { ($0.id, $0.name) }) { first, _ in first }
    var changed = false
    let refreshed = peripherals.map { peripheral -> BluetoothPeripheral in
      guard let live = liveNames[peripheral.id],
        !live.isEmpty, live != BluetoothPeripheral.unknownName, live != peripheral.name
      else { return peripheral }
      changed = true
      var updated = peripheral
      updated.name = live
      return updated
    }
    if changed { peripherals = refreshed }
  }

  private func savePeripherals() {
    do {
      let encoded = try JSONEncoder().encode(peripherals)
      peripheralsData = encoded
    } catch {
      Log.bluetooth.error("Failed to save peripherals: \(error)")
    }
  }

  private func saveTypeOverrides() {
    do {
      typeOverridesData = try JSONEncoder().encode(typeOverrides)
    } catch {
      Log.bluetooth.error("Failed to save type overrides: \(error)")
    }
  }

  private func loadTypeOverrides() {
    guard !typeOverridesData.isEmpty else { return }
    do {
      typeOverrides = try JSONDecoder().decode(
        [String: PeripheralType].self, from: typeOverridesData)
    } catch {
      Log.bluetooth.error("Failed to load type overrides: \(error)")
    }
  }

  private func saveDeviceClasses() {
    do {
      deviceClassesData = try JSONEncoder().encode(deviceClasses)
    } catch {
      Log.bluetooth.error("Failed to save device classes: \(error)")
    }
  }

  private func loadDeviceClasses() {
    guard !deviceClassesData.isEmpty else { return }
    do {
      deviceClasses = try JSONDecoder().decode([String: UInt32].self, from: deviceClassesData)
    } catch {
      Log.bluetooth.error("Failed to load device classes: \(error)")
    }
  }

  private func savePINPairingAddresses() {
    do {
      pinPairingAddressesData = try JSONEncoder().encode(pinPairingAddresses.sorted())
    } catch {
      Log.bluetooth.error("Failed to save PIN-pairing peripherals: \(error)")
    }
  }

  private func loadPINPairingAddresses() {
    guard !pinPairingAddressesData.isEmpty else { return }
    do {
      pinPairingAddresses = Set(
        try JSONDecoder().decode([String].self, from: pinPairingAddressesData))
    } catch {
      Log.bluetooth.error("Failed to load PIN-pairing peripherals: \(error)")
    }
  }

  private func loadKeptPairingAddresses() {
    let defaults = UserDefaults.standard
    var stored = Set(defaults.stringArray(forKey: Self.keptPairingAddressesDefaultsKey) ?? [])
    if defaults.bool(forKey: Self.legacyKeepPairingsOnSwitchDefaultsKey) {
      defaults.set(true, forKey: Self.choosesKeptPairingsDefaultsKey)
      stored.formUnion(peripherals.map(\.id))
    }
    defaults.removeObject(forKey: Self.legacyKeepPairingsOnSwitchDefaultsKey)
    keptPairingAddresses = stored
  }

  private func loadPeripherals() {
    do {
      peripherals = try JSONDecoder().decode([BluetoothPeripheral].self, from: peripheralsData)
    } catch {
      Log.bluetooth.error("Failed to load peripherals: \(error)")
    }
  }

  // MARK: - Helper Methods

  private func validateBluetoothState() -> Bool {
    let powerState = IOBluetoothHostController.default().powerState
    guard powerState != kBluetoothHCIPowerStateOFF else {
      Log.bluetooth.notice("Bluetooth is turned off")
      return false
    }
    return true
  }

  private func validateDeviceExists(_ peripheral: BluetoothPeripheral) -> Bool {
    guard IOBluetoothDevice(addressString: peripheral.id) != nil else {
      Log.bluetooth.error("Device not found: \(peripheral.name)")
      return false
    }
    return true
  }

  private func getBluetoothDevice(for peripheral: BluetoothPeripheral) -> IOBluetoothDevice? {
    guard let device = IOBluetoothDevice(addressString: peripheral.id) else {
      Log.bluetooth.error("Device not found: \(peripheral.name)")
      return nil
    }
    return device
  }
}

extension BluetoothPeripheralStore {
  /// Aggregate connection state across all registered peripherals.
  enum ConnectionStatus {
    case allConnected
    case allDisconnected
    case partial
  }

  /// Queries the live IOBluetooth state on `bluetoothQueue` and returns on
  /// main. Snapshots `peripherals` on main before hopping so we never read
  /// the `@Published` array from a background thread.
  func checkActualConnectionStatusAsync(completion: @escaping (ConnectionStatus) -> Void) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.checkActualConnectionStatusAsync(completion: completion)
      }
      return
    }

    let snapshot = peripherals
    bluetoothQueue.async {
      var connectedCount = 0
      var totalCount = 0
      for peripheral in snapshot {
        if let device = IOBluetoothDevice(addressString: peripheral.id) {
          totalCount += 1
          if device.isConnected() { connectedCount += 1 }
        }
      }
      let status: ConnectionStatus
      if totalCount == 0 || connectedCount == 0 {
        status = .allDisconnected
      } else if connectedCount == totalCount {
        status = .allConnected
      } else {
        status = .partial
      }
      DispatchQueue.main.async { completion(status) }
    }
  }
}

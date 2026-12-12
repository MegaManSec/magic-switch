import SwiftUI

/// View responsible for managing Bluetooth peripheral device connections and settings
struct BluetoothPeripheralSettingsView: View {
  // MARK: - Dependencies

  @StateObject private var bluetoothStore = BluetoothPeripheralStore.shared

  // MARK: - State

  @State private var peripheralToRemove: BluetoothPeripheral?

  /// Polls live Bluetooth state while the tab is visible (see `handleOnAppear`).
  @State private var refreshTimer: Timer?

  // MARK: - View Content

  private var content: some View {
    Form {
      RegisteredPeripheralsSectionView(
        peripherals: bluetoothStore.peripherals,
        onPeripheralToggleConnection: handlePeripheralToggleConnection,
        onPeripheralRemoveRequest: { peripheralToRemove = $0 }
      )

      AvailablePeripheralsSectionView(
        peripherals: bluetoothStore.availablePeripherals,
        hasPairedPeripherals: !bluetoothStore.discoveredPeripherals.isEmpty,
        onPeripheralAdd: handlePeripheralAdd
      )
    }
    .onAppear(perform: handleOnAppear)
    .onDisappear(perform: stopRefreshTimer)
    .alert(item: $peripheralToRemove) { peripheral in
      Alert(
        title: Text("Remove \(peripheral.name)?"),
        message: Text(
          "It will be removed from Magic Switch's list. Its Bluetooth pairing is not affected. You can add it again from Available Peripherals while it's paired with this Mac."
        ),
        primaryButton: .destructive(Text("Remove")) {
          bluetoothStore.removeFromList(peripheral)
        },
        secondaryButton: .cancel()
      )
    }
  }

  var body: some View {
    if #available(macOS 13.0, *) {
      content.formStyle(.grouped)
    } else {
      content
    }
  }

  // MARK: - Private Methods

  private func handlePeripheralToggleConnection(_ peripheral: BluetoothPeripheral) {
    switch bluetoothStore.connectionState(for: peripheral.id) {
    case .connected:
      // Symmetric to the disconnected case: release locally then ask the
      // peer to take it, so a "Send" actually hands the
      // peripheral over instead of leaving it floating.
      bluetoothStore.sendPeripheralToPeer(peripheral)
    case .disconnected:
      // Ask the peer to release first if it's holding the peripheral —
      // pairing locally without that step would just hang.
      bluetoothStore.takePeripheralFromPeer(peripheral)
    case .connecting, .releasing:
      break  // In flight; the button cancels (pairing) or is disabled (sending).
    }
  }

  private func handlePeripheralAdd(_ peripheral: BluetoothPeripheral) {
    bluetoothStore.addPeripheral(peripheral)
  }

  private func handleOnAppear() {
    bluetoothStore.fetchConnectedPeripherals()
    startRefreshTimer()
  }

  /// Re-snapshot Bluetooth every couple of seconds while this tab is on screen,
  /// so a device renamed in System Settings → Bluetooth updates here live (and
  /// connection states stay fresh) without having to switch tabs. The snapshot
  /// no-ops `@Published` state when nothing changed, and `.default`-mode timers
  /// don't fire while a menu is tracking, so an open type picker is undisturbed.
  private func startRefreshTimer() {
    refreshTimer?.invalidate()
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
      BluetoothPeripheralStore.shared.fetchConnectedPeripherals()
    }
  }

  private func stopRefreshTimer() {
    refreshTimer?.invalidate()
    refreshTimer = nil
  }
}

// MARK: - Supporting Views

/// Section for displaying registered Bluetooth peripherals
private struct RegisteredPeripheralsSectionView: View {
  // MARK: - Properties

  let peripherals: [BluetoothPeripheral]
  let onPeripheralToggleConnection: (BluetoothPeripheral) -> Void
  let onPeripheralRemoveRequest: (BluetoothPeripheral) -> Void

  var body: some View {
    Section(header: Text("Registered Peripherals")) {
      if peripherals.isEmpty {
        Text(
          "Add a paired Bluetooth peripheral from \"Available Peripherals\" below to manage it from the menu bar."
        )
        .font(.callout)
        .foregroundColor(.secondary)
      } else {
        PeripheralListView(
          peripherals: peripherals,
          showConnectionStatus: true,
          primaryAction: onPeripheralToggleConnection,
          secondaryAction: onPeripheralRemoveRequest
        )
      }
    }
  }
}

/// Section for displaying available Bluetooth peripherals
private struct AvailablePeripheralsSectionView: View {
  let peripherals: [BluetoothPeripheral]
  let hasPairedPeripherals: Bool
  let onPeripheralAdd: (BluetoothPeripheral) -> Void

  var body: some View {
    Section(header: Text("Available Peripherals")) {
      if peripherals.isEmpty {
        Text(
          hasPairedPeripherals
            ? String(localized: "Every Bluetooth peripheral paired with this Mac is already added.")
            : String(
              localized:
                "No Bluetooth peripherals are paired with this Mac. Pair one in System Settings → Bluetooth first."
            )
        )
        .font(.callout)
        .foregroundColor(.secondary)
      } else {
        PeripheralListView(
          peripherals: peripherals,
          showConnectionStatus: false,
          primaryAction: onPeripheralAdd
        )
      }
    }
  }
}

/// List view for displaying Bluetooth peripherals
private struct PeripheralListView: View {
  let peripherals: [BluetoothPeripheral]
  let showConnectionStatus: Bool
  let primaryAction: (BluetoothPeripheral) -> Void
  var secondaryAction: ((BluetoothPeripheral) -> Void)?

  var body: some View {
    // Rows go straight into the enclosing Form Section — a nested List here
    // gives each row a taller default height than its content, which
    // top-aligns short rows (e.g. the icon-only Available row) instead of
    // centering them. Letting the Form own the row layout keeps content
    // vertically centered.
    ForEach(peripherals) { peripheral in
      PeripheralRowView(
        peripheral: peripheral,
        showConnectionStatus: showConnectionStatus,
        primaryAction: { primaryAction(peripheral) },
        secondaryAction: secondaryAction.map { action in
          { action(peripheral) }
        }
      )
    }
  }
}

/// Row view for displaying individual Bluetooth peripheral
private struct PeripheralRowView: View {
  let peripheral: BluetoothPeripheral
  let showConnectionStatus: Bool
  let primaryAction: () -> Void
  var secondaryAction: (() -> Void)?

  @ObservedObject private var store = BluetoothPeripheralStore.shared
  @ObservedObject private var networkStore = NetworkDeviceStore.shared
  @ObservedObject private var pairing = PairingStore.shared
  @ObservedObject private var bluetooth = BluetoothManager.shared
  @AppStorage(BluetoothPeripheralStore.choosesKeptPairingsDefaultsKey)
  private var choosesKeptPairings: Bool = false

  private var connectionState: PeripheralConnectionState {
    store.connectionState(for: peripheral.id)
  }

  private var resolvedType: PeripheralType {
    store.peripheralType(for: peripheral)
  }

  /// Why the other Mac can't take a released peripheral right now — the same
  /// gate as the menu's peripheral rows, so Send is never offered where the
  /// menu greys the row out. Sending with no reachable peer would just
  /// disconnect the peripheral from both Macs.
  private var sendBlocker: SwitchBlocker? { networkStore.switchBlocker() }

  /// The peer this Mac hands peripherals to, for the "Sending to …" line.
  private var peerName: String? {
    networkStore.networkDevices.first?.name
  }

  var body: some View {
    HStack {
      typeMenu
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text(peripheral.name)
        statusLine
      }
      Spacer()
      // Published store state, not a direct registry read: the level often
      // appears in the registry a beat after `.connected`, and only a
      // `@Published` change re-renders this row when that happens. The
      // tab's 2s snapshot timer keeps it fresh from there.
      if showConnectionStatus, connectionState == .connected,
        let battery = store.batteryLevels[peripheral.id]
      {
        Text(battery.formatted(.percent))
          .font(.caption)
          .foregroundColor(.secondary)
          .help("Battery level of \(peripheral.name).")
      }
      if showConnectionStatus {
        connectionButton
          .disabled(store.isFullSetSwitchPending)
        if choosesKeptPairings {
          keepPairingToggle
        }
        Button(action: { secondaryAction?() }) {
          Image(systemName: "minus.circle")
            .foregroundColor(.red)
        }
        .help("Remove this peripheral from Magic Switch's list.")
        .accessibilityLabel("Remove \(peripheral.name) from list")
      } else {
        Button(action: primaryAction) {
          Image(systemName: "plus.circle")
            .foregroundColor(.blue)
        }
        .help("Add this peripheral to Magic Switch's list.")
        .accessibilityLabel("Add \(peripheral.name) to list")
      }
    }
  }

  /// In-flight state and the inline failure line, beside the name so the row
  /// keeps one height whatever the peripheral is doing.
  @ViewBuilder private var statusLine: some View {
    if connectionState == .connecting {
      Text(
        store.canCancelConnect(peripheral.id)
          ? String(localized: "Pairing…") : String(localized: "Waiting for the other Mac…")
      )
      .font(.system(size: 9))
      .foregroundColor(.secondary)
      .lineLimit(1)
    }

    // Name the destination Mac while a handoff is in flight — the button
    // only shows "Sending…", which doesn't say where it's going.
    if connectionState == .releasing {
      Text(
        peerName.map { String(localized: "Sending to \($0)…") }
          ?? String(localized: "Sending…")
      )
      .font(.system(size: 9))
      .foregroundColor(.secondary)
      .lineLimit(1)
    }

    // Mirrors the dropdown's inline failure line. The store auto-fades the
    // message after 5s (and clears it on a fresh attempt), so this appears
    // and disappears on its own — no extra state to manage here.
    if let error = store.peripheralOperationError[peripheral.id] {
      Text(error)
        .font(.system(size: 9))
        .foregroundColor(.red)
        .lineLimit(1)
    } else if showConnectionStatus, connectionState == .disconnected,
      store.awaitingReconnect.contains(peripheral.id), bluetooth.isPoweredOn
    {
      Text("Switch it off and on to connect")
        .font(.system(size: 9))
        .foregroundColor(.secondary)
        .lineLimit(1)
    } else if showConnectionStatus, connectionState != .connecting, connectionState != .releasing,
      store.needsTypedCode(peripheral.id)
    {
      Text("Needs a code to switch")
        .font(.system(size: 9))
        .foregroundColor(.secondary)
        .lineLimit(1)
        .help(
          "Uses an older kind of Bluetooth pairing. Each time it moves to a Mac, type \(BluetoothPeripheralStore.typedPairingCode) on it, then press Return."
        )
    }
  }

  /// The type glyph centered on a fixed canvas. Native menus flatten their
  /// label to one image and ignore SwiftUI frames inside it, so this is what
  /// keeps every row's icon center, and the arrow beside it, in one column.
  private var typeIcon: NSImage {
    let symbolName = resolvedType.symbolName
    let image = NSImage(size: NSSize(width: 24, height: 18), flipped: false) { rect in
      guard
        let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
          .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
      else { return false }
      let size = symbol.size
      symbol.draw(
        in: NSRect(
          x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2,
          width: size.width, height: size.height))
      return true
    }
    image.isTemplate = true
    return image
  }

  /// Leading icon that doubles as a type picker. Shows the resolved glyph;
  /// tapping it overrides the auto-detected type (or resets to Automatic). The
  /// override is stored per address, so setting it on an Available peripheral
  /// carries over once it's added.
  private var typeMenu: some View {
    Menu {
      Button {
        store.setTypeOverride(nil, for: peripheral.id)
      } label: {
        Label("Automatic", systemImage: "wand.and.stars")
      }
      Divider()
      ForEach(PeripheralType.selectable, id: \.self) { type in
        Button {
          store.setTypeOverride(type, for: peripheral.id)
        } label: {
          Label(type.label, systemImage: type.symbolName)
        }
      }
    } label: {
      Image(nsImage: typeIcon)
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .frame(width: 44, alignment: .leading)
    .accessibilityLabel("Set the icon for \(peripheral.name)")
    .accessibilityValue(resolvedType.label)
    .help("Set the icon for \(peripheral.name). Choose Automatic to detect it from the device.")
  }

  private var keepPairingToggle: some View {
    let isOn = store.keptPairingAddresses.contains(peripheral.id)
    return Toggle(
      isOn: Binding(
        get: { isOn },
        set: { store.setKeepsPairing($0, for: peripheral.id) }
      )
    ) {
      Image(systemName: isOn ? "link.circle.fill" : "link.circle")
        .foregroundColor(isOn ? nil : .secondary)
    }
    .toggleStyle(.button)
    .help(
      "Switch this peripheral by reconnecting instead of re-pairing, so it stays paired to both Macs. Do the same on your other Mac. Not for Apple's Magic keyboard, trackpad, or mouse."
    )
    .accessibilityLabel("Switch \(peripheral.name) without unpairing")
  }

  private func actionLabel(_ title: String) -> some View {
    Text(title)
  }

  @ViewBuilder
  private var connectionButton: some View {
    switch connectionState {
    case .connected:
      Button(action: primaryAction) {
        actionLabel(
          String(localized: "Send", comment: "Button: send this peripheral to the other Mac"))
      }
      .disabled(sendBlocker != nil)
      .accessibilityLabel(String(localized: "Send \(peripheral.name) to the other Mac"))
      .help(
        sendBlocker?.userMessage
          ?? String(
            localized: "Send this peripheral to the other Mac, which takes it over automatically.")
      )
    case .connecting:
      Button(action: { store.cancelConnect(peripheral) }) {
        actionLabel(String(localized: "Cancel"))
      }
      .disabled(!store.canCancelConnect(peripheral.id))
      .accessibilityLabel(String(localized: "Cancel pairing \(peripheral.name)"))
      .help(
        store.canCancelConnect(peripheral.id)
          ? "Pairing in progress. Click to cancel."
          : "Asking the other Mac to release this peripheral…"
      )
    case .releasing:
      Button(action: {}) { actionLabel(String(localized: "Sending…")) }
        .disabled(true)
        .accessibilityLabel(String(localized: "Sending \(peripheral.name) to the other Mac…"))
        .help("Sending this peripheral to the other Mac…")
    case .disconnected:
      Button(action: primaryAction) {
        actionLabel(String(localized: "Take", comment: "Button: take this peripheral to this Mac"))
      }
      .accessibilityLabel(String(localized: "Take \(peripheral.name) to this Mac"))
      .help(
        "Take this peripheral to this Mac. If the other Mac currently holds it, it will be asked to release it first."
      )
    }
  }
}

// MARK: - Preview

#Preview {
  BluetoothPeripheralSettingsView()
}

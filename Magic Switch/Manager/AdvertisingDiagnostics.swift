import Foundation
import dnssd

/// Advisory discovery health, surfaced in the Macs tab. The failure it
/// exists for is otherwise silent: mDNSResponder accepts a registration but
/// never puts it on the wire (MDM's `NoMulticastAdvertisements`), so the
/// peer simply never sees this Mac. `NetServiceBrowser` hides interface
/// indexes, so the self-check browses via the dnssd C API: an own instance
/// seen only on the local-only pseudo-interface is not on the air.
final class AdvertisingDiagnostics: ObservableObject {
  static let shared = AdvertisingDiagnostics()

  /// Publish health ("your other Mac can't see this one") and search health
  /// ("this Mac can't see others") fail independently — separate slots so
  /// the self-check's verdict can't wipe a search advisory, or vice versa.
  @Published private(set) var publishWarning: String?
  @Published private(set) var searchWarning: String?
  /// Bonjour answered kDNSServiceErr_PolicyDenied: Local Network access is off.
  @Published private(set) var localNetworkDenied = false

  private static let settleTime: TimeInterval = 10
  private static let deniedRetryTime: TimeInterval = 5
  private let queue = DispatchQueue(label: "com.magicswitch.diagnostics")
  private var browseRef: DNSServiceRef?
  private var ownName: String?
  private var seenOnWire = false
  private var checkDenied = false
  private var denied = false
  /// Ties each settle timer to its own browse, so a republish restarting the
  /// check can't have the previous timer report (and stop) the new one.
  private var checkGeneration = 0

  private init() {}

  func servicePublished(name: String) {
    queue.async { self.startSelfCheck(name: name) }
  }

  func servicePublishFailed() {
    // No instance to look for, so the settle timer can't clear the warning
    // posted here; the browse still catches a Local Network denial.
    reportPublish(Self.notAdvertisingMessage())
    queue.async { self.startSelfCheck(name: nil) }
  }

  func serviceSearchStarted() {
    reportSearch(nil)
  }

  func serviceSearchFailed() {
    reportSearch(
      String(
        localized:
          "This Mac couldn't search for other Macs. Use + to add yours by address."
      )
    )
  }

  private func startSelfCheck(name: String?) {
    stopBrowse()
    // Invalidate the previous check's settle timer before any early return —
    // it would otherwise report on the state this restart just reset.
    checkGeneration += 1
    ownName = name
    seenOnWire = false
    checkDenied = false
    var ref: DNSServiceRef?
    let context = Unmanaged.passUnretained(self).toOpaque()
    let err = DNSServiceBrowse(
      &ref, 0, 0, "_magicswitch._tcp", "local.",
      { _, _, interfaceIndex, errorCode, serviceName, _, _, context in
        guard let context = context else { return }
        let diagnostics = Unmanaged<AdvertisingDiagnostics>.fromOpaque(context)
          .takeUnretainedValue()
        if errorCode == kDNSServiceErr_PolicyDenied {
          diagnostics.handleLocalNetworkDenied()
          return
        }
        guard errorCode == kDNSServiceErr_NoError, let serviceName = serviceName else { return }
        diagnostics.handleBrowseResult(
          name: String(cString: serviceName), interfaceIndex: interfaceIndex)
      }, context)
    if err == kDNSServiceErr_PolicyDenied {
      handleLocalNetworkDenied()
      return
    }
    guard err == kDNSServiceErr_NoError, let browse = ref else { return }
    DNSServiceSetDispatchQueue(browse, queue)
    browseRef = browse
    let generation = checkGeneration
    queue.asyncAfter(deadline: .now() + Self.settleTime) { [weak self] in
      self?.finishSelfCheck(generation: generation)
    }
  }

  private func handleBrowseResult(name: String, interfaceIndex: UInt32) {
    guard interfaceIndex != kDNSServiceInterfaceIndexLocalOnly else { return }
    setDenied(false)
    guard name == ownName, !seenOnWire else { return }
    seenOnWire = true
    reportPublish(nil)
  }

  private func handleLocalNetworkDenied() {
    guard !checkDenied else { return }
    checkDenied = true
    checkGeneration += 1
    setDenied(true)
    reportPublish(nil)
    let generation = checkGeneration
    queue.asyncAfter(deadline: .now() + Self.deniedRetryTime) { [weak self] in
      guard let self = self, generation == self.checkGeneration else { return }
      self.startSelfCheck(name: self.ownName)
    }
  }

  private func finishSelfCheck(generation: Int) {
    guard generation == checkGeneration else { return }
    stopBrowse()
    if denied {
      // The store republishes on this transition, restarting the check.
      setDenied(false)
      return
    }
    reportPublish(seenOnWire ? nil : Self.notAdvertisingMessage())
  }

  private func setDenied(_ value: Bool) {
    guard denied != value else { return }
    denied = value
    Log.network.notice("Local Network access \(value ? "denied" : "allowed")")
    DispatchQueue.main.async { self.localNetworkDenied = value }
  }

  private func stopBrowse() {
    if let ref = browseRef {
      DNSServiceRefDeallocate(ref)
      browseRef = nil
    }
  }

  private func reportPublish(_ message: String?) {
    DispatchQueue.main.async { self.publishWarning = message }
  }

  private func reportSearch(_ message: String?) {
    DispatchQueue.main.async { self.searchWarning = message }
  }

  private static func notAdvertisingMessage() -> String {
    if advertisingDisabledByPolicy() {
      return String(
        localized:
          "A policy on this Mac (NoMulticastAdvertisements) keeps your other Mac from finding it by itself.",
        comment: "Keep NoMulticastAdvertisements as is; it is the name of a macOS policy setting"
      )
    }
    return String(
      localized:
        "Your other Mac can't find this one on the network by itself."
    )
  }

  /// Best-effort: the sandbox usually denies this read, and the generic
  /// wording stands.
  private static func advertisingDisabledByPolicy() -> Bool {
    let value = CFPreferencesCopyValue(
      "NoMulticastAdvertisements" as CFString,
      "com.apple.mDNSResponder" as CFString,
      kCFPreferencesAnyUser,
      kCFPreferencesAnyHost)
    return (value as? NSNumber)?.boolValue ?? false
  }
}

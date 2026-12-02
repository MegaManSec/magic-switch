import CoreGraphics
import Foundation
import IOKit

/// Reads the active input source (VESA MCCS VCP `0x60`) from external monitors
/// via DDC/CI over `IOAVService` (Apple Silicon).
enum MonitorInputService {
  /// Whether DDC/CI input reading is available in this build and on this host.
  static var isSupported: Bool {
    #if !APP_STORE && arch(arm64)
      return IOAVBridge.shared != nil
    #else
      return false
    #endif
  }

  /// Human-friendly label for a VCP `0x60` value, falling back to `"Input N"`
  /// for vendor-specific codes (e.g. Samsung Odyssey `5`).
  static func label(for input: Int) -> String {
    switch input {
    case 1, 2: return "VGA \(input)"
    case 3, 4: return "DVI \(input - 2)"
    case 15, 16: return "DisplayPort \(input - 14)"
    case 17, 18: return "HDMI \(input - 16)"
    case 27: return "USB-C"
    default: return String(localized: "Input \(input)")
    }
  }

  /// Reads VCP `0x60` (Input Source) for `displayID` synchronously.
  /// Call from one serial background queue — each DDC/CI read sleeps ~40 ms
  /// while the monitor prepares its I2C reply.
  static func readInputSource(for displayID: CGDirectDisplayID) -> Int? {
    #if !APP_STORE
      guard let bridge = IOAVBridge.shared else { return nil }
      guard
        let service = services[displayID] ?? matchingAVService(for: displayID, bridge: bridge)
      else { return nil }
      services[displayID] = service

      for _ in 0..<2 {
        if let value = readVCP60(service: service, bridge: bridge) {
          failedReads.removeValue(forKey: displayID)
          return value
        }
        usleep(20_000)
      }
      let failed = (failedReads[displayID] ?? 0) + 1
      failedReads[displayID] = failed
      if failed % Constants.failedReadsBeforeRematch == 0 {
        services.removeValue(forKey: displayID)
      }
      return nil
    #else
      return nil
    #endif
  }

  /// Match every display to its service again on the next read. Call from the
  /// same queue as `readInputSource`.
  static func forgetServices() {
    #if !APP_STORE
      services.removeAll()
      failedReads.removeAll()
    #endif
  }

  #if !APP_STORE
    private enum Constants {
      static let ddcChipAddress: UInt32 = 0x37
      static let ddcDataAddress: UInt32 = 0x51
      static let edidChipAddress: UInt32 = 0x50
      static let vcpInputSource: UInt8 = 0x60
      static let replyWaitMicros: useconds_t = 40_000
      static let edidHeader: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
      static let failedReadsBeforeRematch = 5
    }

    /// The service matched to each display.
    private static var services: [CGDirectDisplayID: CFTypeRef] = [:]

    /// Failed reads in a row per display.
    private static var failedReads: [CGDirectDisplayID: Int] = [:]

    private final class IOAVBridge {
      typealias CreateWithServiceFn =
        @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
      typealias WriteI2CFn =
        @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> IOReturn
      typealias ReadI2CFn =
        @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutablePointer<UInt8>, UInt32) -> IOReturn

      let createWithService: CreateWithServiceFn
      let writeI2C: WriteI2CFn
      let readI2C: ReadI2CFn

      static let shared: IOAVBridge? = IOAVBridge()

      private init?() {
        guard
          let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
          let createSym = dlsym(handle, "IOAVServiceCreateWithService"),
          let writeSym = dlsym(handle, "IOAVServiceWriteI2C"),
          let readSym = dlsym(handle, "IOAVServiceReadI2C")
        else {
          return nil
        }
        self.createWithService = unsafeBitCast(createSym, to: CreateWithServiceFn.self)
        self.writeI2C = unsafeBitCast(writeSym, to: WriteI2CFn.self)
        self.readI2C = unsafeBitCast(readSym, to: ReadI2CFn.self)
      }
    }

    private struct EDIDIdentity {
      let vendor: UInt32
      let model: UInt32
      let serial: UInt32
    }

    private static func matchingAVService(
      for displayID: CGDirectDisplayID, bridge: IOAVBridge
    ) -> CFTypeRef? {
      var iterator: io_iterator_t = 0
      let kr = IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator)
      guard kr == KERN_SUCCESS else { return nil }
      defer { IOObjectRelease(iterator) }

      let targetVendor = CGDisplayVendorNumber(displayID)
      let targetModel = CGDisplayModelNumber(displayID)
      let targetSerial = CGDisplaySerialNumber(displayID)

      var externalServices: [CFTypeRef] = []
      var matches: [CFTypeRef] = []
      while case let entry = IOIteratorNext(iterator), entry != 0 {
        defer { IOObjectRelease(entry) }
        let location =
          IORegistryEntryCreateCFProperty(
            entry, "Location" as CFString, kCFAllocatorDefault, 0
          )?.takeRetainedValue() as? String
        guard location == "External",
          let avService = bridge.createWithService(kCFAllocatorDefault, entry)?.takeRetainedValue()
        else { continue }

        externalServices.append(avService)

        if let edid = readEDIDIdentity(service: avService, bridge: bridge),
          edid.vendor == targetVendor && edid.model == targetModel
            && (edid.serial == targetSerial || targetSerial == 0)
        {
          matches.append(avService)
        }
      }
      // Identical monitors without serials can't be told apart.
      if !matches.isEmpty {
        return matches.count == 1 ? matches[0] : nil
      }

      // Single external display fallback when EDID serial/match is unavailable.
      if externalServices.count == 1, externalOnlineDisplayCount() == 1 {
        return externalServices[0]
      }
      return nil
    }

    private static func externalOnlineDisplayCount() -> Int {
      var ids = [CGDirectDisplayID](repeating: 0, count: 16)
      var count: UInt32 = 0
      guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return 0 }
      return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }.count
    }

    private static func readEDIDIdentity(service: CFTypeRef, bridge: IOAVBridge) -> EDIDIdentity? {
      var edid = [UInt8](repeating: 0, count: 128)
      guard bridge.readI2C(service, Constants.edidChipAddress, 0x00, &edid, 128) == kIOReturnSuccess
      else {
        return nil
      }
      guard Array(edid.prefix(8)) == Constants.edidHeader else { return nil }
      let vendor = (UInt32(edid[8]) << 8) | UInt32(edid[9])
      let model = (UInt32(edid[11]) << 8) | UInt32(edid[10])
      let serial =
        UInt32(edid[12]) | (UInt32(edid[13]) << 8) | (UInt32(edid[14]) << 16)
        | (UInt32(edid[15]) << 24)
      return EDIDIdentity(vendor: vendor, model: model, serial: serial)
    }

    private static func readVCP60(service: CFTypeRef, bridge: IOAVBridge) -> Int? {
      var packet: [UInt8] = [0x82, 0x01, Constants.vcpInputSource, 0x00]
      packet[3] = 0x6E ^ 0x51 ^ packet[0] ^ packet[1] ^ packet[2]

      guard
        bridge.writeI2C(
          service, Constants.ddcChipAddress, Constants.ddcDataAddress, &packet,
          UInt32(packet.count)) == kIOReturnSuccess
      else {
        return nil
      }

      usleep(Constants.replyWaitMicros)

      var reply = [UInt8](repeating: 0, count: 12)
      guard
        bridge.readI2C(
          service, Constants.ddcChipAddress, Constants.ddcDataAddress, &reply,
          UInt32(reply.count)) == kIOReturnSuccess
      else {
        return nil
      }

      // DDC/CI Get VCP Feature Reply:
      // [0]=0x6E [1]=0x88 [2]=0x02 [3]=result(0x00) [4]=vcp(0x60) [5]=type [6..7]=max [8..9]=cur [10]=chk
      guard reply[0] == 0x6E, reply[2] == 0x02, reply[3] == 0x00,
        reply[4] == Constants.vcpInputSource
      else {
        return nil
      }
      var checksum: UInt8 = 0x50
      for i in 0..<10 { checksum ^= reply[i] }
      guard reply[10] == checksum else { return nil }

      return (Int(reply[8]) << 8) | Int(reply[9])
    }
  #endif
}

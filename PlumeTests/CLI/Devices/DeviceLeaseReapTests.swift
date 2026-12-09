import Foundation
import Testing
@testable import Plume

struct DeviceLeaseReapTests {
    let now = Date(timeIntervalSince1970: 10_000)

    func lease(_ kind: DeviceKind, avd: String? = nil, expiresIn: TimeInterval = 600) -> DeviceLease {
        DeviceLease(kind: kind, avd: avd, owner: .label("o"), claimedAt: now.addingTimeInterval(-60), expiresAt: now.addingTimeInterval(expiresIn))
    }

    @Test func dropsExpiredLeases() {
        var registry = DeviceRegistry(devices: ["R5": lease(.physical, expiresIn: -1), "R6": lease(.physical)])
        let messages = registry.reap(liveKeys: ["R5", "R6"], emulatorAVDs: [:], now: now)
        #expect(Set(registry.devices.keys) == ["R6"])
        #expect(messages == ["reaped expired lease on R5 (o)"])
    }

    @Test func dropsLocalLeasesWhoseSerialVanished() {
        var registry = DeviceRegistry(devices: ["R5": lease(.physical), "emulator-5554": lease(.emulator, avd: "P")])
        registry.reap(liveKeys: ["R9"], emulatorAVDs: [:], now: now)
        #expect(registry.devices.isEmpty)
    }

    @Test func anEmptyAdbListVanishesNothing() {
        let leased = DeviceRegistry(devices: ["R5": lease(.physical), "emulator-5554": lease(.emulator, avd: "P")])
        var registry = leased
        #expect(registry.reap(liveKeys: [], emulatorAVDs: [:], now: now).isEmpty)
        #expect(registry == leased)
    }

    @Test func dropsAnEmulatorSerialNowOnAnotherAVD() {
        var registry = DeviceRegistry(devices: ["emulator-5554": lease(.emulator, avd: "Pixel_8")])
        let kept = registry
        registry.reap(liveKeys: ["emulator-5554"], emulatorAVDs: ["emulator-5554": "Tablet"], now: now)
        #expect(registry.devices.isEmpty)

        var unresolved = kept
        unresolved.reap(liveKeys: ["emulator-5554"], emulatorAVDs: [:], now: now)
        #expect(unresolved == kept)
        var same = kept
        same.reap(liveKeys: ["emulator-5554"], emulatorAVDs: ["emulator-5554": "Pixel_8"], now: now)
        #expect(same == kept)
    }

    /// The grace leaves the owning app time to end the reservation before anyone drops its lease.
    @Test func remoteLeasesIgnoreAdbAndGoOnlyAfterTheGracePastExpiry() {
        var registry = DeviceRegistry(devices: [
            "remote:a": lease(.remote), "remote:b": lease(.remote, expiresIn: -1), "remote:c": lease(.remote, expiresIn: -301),
        ])
        registry.reap(liveKeys: [], emulatorAVDs: [:], now: now)
        #expect(Set(registry.devices.keys) == ["remote:a", "remote:b"])
    }

    @Test func aWifiSerialKeysByThePhonesSerialNumber() {
        #expect(DeviceRegistry.phoneKey(adbSerial: "192.168.1.20:41234", hardwareSerial: "R5") == "R5")
        #expect(DeviceRegistry.phoneKey(adbSerial: "adb-R5-abc._adb-tls-connect._tcp", hardwareSerial: "R5") == "R5")
        #expect(DeviceRegistry.phoneKey(adbSerial: "192.168.1.20:41234", hardwareSerial: nil) == "192.168.1.20:41234")
        #expect(DeviceRegistry.phoneKey(adbSerial: "192.168.1.20:41234", hardwareSerial: "0123456789ABCDEF") == "192.168.1.20:41234")
        #expect(DeviceRegistry.phoneKey(adbSerial: "R5", hardwareSerial: "other") == "R5")
    }

    @Test func aPhoneLeaseStaysWhileAnyOfItsConnectionsIsListed() {
        var registry = DeviceRegistry(devices: ["R5": lease(.physical)])
        registry.reap(liveKeys: ["192.168.1.20:41234", "R5"], emulatorAVDs: [:], now: now)
        #expect(registry.devices.keys.sorted() == ["R5"])
    }

    /// Older builds keyed a Wi-Fi lease by its address; the next command moves it to the phone.
    @Test func trackingMovesALeaseKeyedByAnAddressToItsPhone() {
        var old = lease(.physical)
        old.serial = "192.168.1.20:41234"
        var registry = DeviceRegistry(devices: ["192.168.1.20:41234": old])
        let changed = registry.trackPhones(
            phoneKeys: ["192.168.1.20:41234": "R5"], connections: ["R5": ["192.168.1.20:41234"]]
        )
        #expect(changed)
        #expect(registry.devices == ["R5": old])
    }

    @Test func trackingLeavesTwoLeasesOnOnePhoneAlone() {
        var wifi = lease(.physical)
        wifi.serial = "192.168.1.20:41234"
        var usb = lease(.physical)
        usb.serial = "R5"
        let both = DeviceRegistry(devices: ["192.168.1.20:41234": wifi, "R5": usb])
        var registry = both
        let changed = registry.trackPhones(
            phoneKeys: ["192.168.1.20:41234": "R5", "R5": "R5"], connections: ["R5": ["R5", "192.168.1.20:41234"]]
        )
        #expect(!changed)
        #expect(registry == both)
    }

    @Test func trackingPointsAPhoneLeaseAtAConnectionThatIsStillUp() {
        var held = lease(.physical)
        held.serial = "192.168.1.20:41234"
        var registry = DeviceRegistry(devices: ["R5": held])
        let moved = registry.trackPhones(phoneKeys: ["192.168.1.20:5555": "R5"], connections: ["R5": ["192.168.1.20:5555"]])
        #expect(moved)
        #expect(registry.devices["R5"]?.serial == "192.168.1.20:5555")

        let movedAgain = registry.trackPhones(
            phoneKeys: ["192.168.1.20:5555": "R5", "R5": "R5"], connections: ["R5": ["R5", "192.168.1.20:5555"]]
        )
        #expect(!movedAgain)
        #expect(registry.devices["R5"]?.serial == "192.168.1.20:5555")
    }

    @Test func aPhonesCurrentSerialNamesItsLease() {
        var held = lease(.physical)
        held.serial = "192.168.1.20:41234"
        let registry = DeviceRegistry(devices: ["R5": held, "emulator-5554": lease(.emulator, avd: "P")])
        #expect(registry.leaseKey(for: "192.168.1.20:41234") == "R5")
        #expect(registry.leaseKey(for: "R5") == "R5")
        #expect(registry.leaseKey(for: "R6") == nil)
    }

    @Test func dropsPendingEntriesByTTL() {
        let fresh = PendingDevice(owner: .label("o"), kind: .emulator, avd: "A", startedAt: now, expiresAt: now.addingTimeInterval(900))
        var stale = fresh
        stale.expiresAt = now.addingTimeInterval(-1)
        var registry = DeviceRegistry(pending: ["avd:A": fresh, "avd:B": stale])
        let messages = registry.reap(liveKeys: [], emulatorAVDs: [:], now: now)
        #expect(Set(registry.pending.keys) == ["avd:A"])
        #expect(messages == ["reaped stale pending avd:B (o)"])
        #expect(registry.pendingAVDs == ["A"])
    }
}

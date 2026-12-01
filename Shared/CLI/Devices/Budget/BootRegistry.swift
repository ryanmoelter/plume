import Foundation

/// A device Plume booted. Only those get a row, which is what lets Plume tell them from ones booted
/// by hand.
nonisolated struct BootRecord: Codable, Equatable, Sendable {
    var bootedAt: Date
    /// Nil while the device is leased.
    var idleSince: Date?
    /// An emulator a device tab shows is in use until then. The app renews it every minute, so a
    /// tab that closes, or an app that quits, lets it lapse.
    var shownUntil: Date? = nil
    /// An emulator being shut down, which registry.json has no pending entry for. Past it, the
    /// shutdown is taken to have failed.
    var shuttingDownUntil: Date? = nil
    var claimID: UUID? = nil
    var processID: Int32? = nil
    var processInstanceID: String? = nil
    var emulatorSerial: String? = nil
    var emulatorInstanceID: String? = nil
    var shutdownID: UUID? = nil

    func isShown(at now: Date) -> Bool { shownUntil.map { $0 > now } ?? false }
    func isShuttingDown(at now: Date) -> Bool { shuttingDownUntil.map { $0 > now } ?? false }
}

/// `booted.json`, keyed `<kind>:<id>` (`simulator:<udid>`). It sits beside `registry.json` under
/// the same lock, so any kind can track its boots without changing that file's schema.
nonisolated struct BootRegistry: VersionedDeviceFile {
    static let currentVersion = 2

    var version = currentVersion
    var devices: [String: BootRecord] = [:]

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        devices = try container.decodeIfPresent([String: BootRecord].self, forKey: .devices) ?? [:]
    }

    static func key(_ kind: DeviceBootKind, _ id: String) -> String { "\(kind.rawValue):\(id)" }

    subscript(kind: DeviceBootKind, id: String) -> BootRecord? {
        get { devices[Self.key(kind, id)] }
        set { devices[Self.key(kind, id)] = newValue }
    }

    /// The ids of `kind`'s rows.
    func ids(of kind: DeviceBootKind) -> [String] {
        let prefix = kind.rawValue + ":"
        return devices.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
    }
}

/// A file beside `registry.json` with its own version. A newer version than this build knows is
/// refused, never saved over.
nonisolated protocol VersionedDeviceFile: Codable, Equatable, Sendable {
    static var currentVersion: Int { get }
    var version: Int { get set }
    init()
}

nonisolated enum DeviceFileCodec {
    private struct VersionProbe: Decodable {
        var version: Int?
    }

    static func encode(_ value: some Encodable) throws -> Data {
        try DeviceRegistryCodec.makeEncoder().encode(value) + Data("\n".utf8)
    }

    static func decode<File: VersionedDeviceFile>(_ type: File.Type, from data: Data) throws -> File {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let version: Int?
        do {
            version = try decoder.decode(VersionProbe.self, from: data).version
        } catch {
            throw DeviceRegistryCodec.DecodeError.unreadable(DeviceRegistryCodec.describe(error))
        }
        if let version, version > File.currentVersion { throw DeviceRegistryCodec.DecodeError.tooNew(version) }
        do {
            var file = try decoder.decode(File.self, from: data)
            file.version = File.currentVersion
            return file
        } catch {
            throw DeviceRegistryCodec.DecodeError.unreadable(DeviceRegistryCodec.describe(error))
        }
    }
}

nonisolated extension DeviceRegistryStore {
    static let bootedFileName = "booted.json"

    var bootedFile: String { "\(directory)/\(Self.bootedFileName)" }

    /// A missing or empty file is an empty one. An unreadable one throws rather than read as empty,
    /// since the next save would replace it.
    func loadFile<File: VersionedDeviceFile>(_ type: File.Type, at path: String) throws -> File {
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else { return File() }
        do {
            return try DeviceFileCodec.decode(type, from: data)
        } catch DeviceRegistryCodec.DecodeError.tooNew(let version) {
            throw CLIFailure("\(path) has version \(version) — this plume is too old")
        } catch DeviceRegistryCodec.DecodeError.unreadable(let reason) {
            throw CLIFailure("\(path) is unreadable (\(reason)); move it aside to start a new one")
        }
    }

    func saveFile(_ file: some VersionedDeviceFile, at path: String) throws {
        try writeAtomically(DeviceFileCodec.encode(file), to: path)
    }

    func loadBoots() throws -> BootRegistry { try loadFile(BootRegistry.self, at: bootedFile) }
    func saveBoots(_ boots: BootRegistry) throws { try saveFile(boots, at: bootedFile) }
}

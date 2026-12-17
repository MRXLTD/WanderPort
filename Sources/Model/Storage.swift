import Foundation
import CoreLocation

/// Files the user imports are copied into Application Support so they survive relaunches.
enum StoredFile: String, CaseIterable {
    case pairing = "pairing.plist"
    case image = "DeveloperDiskImage.dmg"
    case signature = "DeveloperDiskImage.dmg.signature"

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WanderPort", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var url: URL { Self.directory.appendingPathComponent(rawValue) }
    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    func load() -> Data? { try? Data(contentsOf: url) }

    /// Copies a file picked in the Files app (security-scoped URL) into storage.
    func importFrom(_ picked: URL) throws {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: picked)
        try data.write(to: url, options: .atomic)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    /// Picks up a pairing file the user dropped into WanderPort's own folder
    /// (Files app ▸ On My iPhone ▸ WanderPort, or iTunes File Sharing on a PC).
    /// Returns the file name it imported, if any.
    static func importPairingFromDocuments() -> String? {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let items = try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else { return nil }
        let candidate = items.first {
            ["mobiledevicepairing", "plist"].contains($0.pathExtension.lowercased())
                && (try? Data(contentsOf: $0)).map(looksLikePairing) == true
        }
        guard let candidate, let data = try? Data(contentsOf: candidate) else { return nil }
        do {
            try data.write(to: pairing.url, options: .atomic)
            try? fm.removeItem(at: candidate)
            return candidate.lastPathComponent
        } catch { return nil }
    }

    /// Apple ID sent by the WanderPort PC tool: Documents/WanderPort.wpaccount, a plist with
    /// "appleID" and "password", plus "anisetteState" when the PC signed in with it (the identity
    /// Apple verified with a code). Read once, then deleted (the password moves to the keychain).
    static func takeAccountFromDocuments() -> (appleID: String, password: String, anisette: Data?)? {
        let fm = FileManager.default
        let url = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("WanderPort.wpaccount")
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? fm.removeItem(at: url)
        guard let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = d["appleID"] as? String, let pw = d["password"] as? String, !id.isEmpty, !pw.isEmpty else { return nil }
        return (id, pw, d["anisetteState"] as? Data)
    }

    /// A pairing file is a property list holding the host's keys and certificates.
    static func looksLikePairing(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return plist["HostPrivateKey"] != nil && plist["HostCertificate"] != nil
    }
}

/// The iOS 16 Developer Disk Image. The 16.4 image is accepted by every iOS 16.4–16.7 release.
/// It is downloaded once, the first time the device reports that no image is mounted.
enum DeveloperImage {
    private static let base = "https://github.com/doronz88/DeveloperDiskImage/raw/main/DeveloperDiskImages/16.4/"

    static var isStored: Bool { StoredFile.image.exists && StoredFile.signature.exists }

    static func download() async throws {
        for (name, file) in [("DeveloperDiskImage.dmg", StoredFile.image),
                             ("DeveloperDiskImage.dmg.signature", StoredFile.signature)] {
            let (tmp, response) = try await URLSession.shared.download(from: URL(string: base + name)!)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            try? FileManager.default.removeItem(at: file.url)
            try FileManager.default.moveItem(at: tmp, to: file.url)
        }
    }
}

struct SavedPlace: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

enum PlacesStore {
    private static let key = "savedPlaces"
    static func load() -> [SavedPlace] {
        guard let d = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([SavedPlace].self, from: d)) ?? []
    }
    static func save(_ places: [SavedPlace]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(places), forKey: key)
    }
}

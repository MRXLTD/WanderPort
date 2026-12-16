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

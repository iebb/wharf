import CryptoKit
import Foundation

/// A place UUID survives edits and Choose Folder Again. Bind the choice to
/// the exact published configuration, not just the UUID and relative path.
struct ShareDestinationChanged: Error {}

extension SharedPlaces {
    private func binding<T: Encodable>(_ value: T, at location: LocationRef) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard var bytes = try? encoder.encode(value) else { return nil }
        if let revision = revisions?[location] { bytes.append(contentsOf: revision.uuidString.utf8) }
        // No credentials, bookmark bytes or server configuration in recents.
        return Data(SHA256.hash(data: bytes))
    }

    func destination(for connection: Connection) -> ShareDestination {
        let location = LocationRef.connection(connection.id)
        var root = ShareDestination.top(location, placeName: connection.name, kind: PlaceKind(connection.service))
        if connection.service != .telegram {
            root.rootBinding = binding(connection, at: location)
            root.startFolder = connection.startFolder.isEmpty ? nil : connection.startFolder
        }
        return root
    }

    func destination(for folder: PickedFolder) -> ShareDestination {
        let location = LocationRef.folder(folder.id)
        var root = ShareDestination.top(location, placeName: folder.name, kind: .files)
        if !folder.bookmark.isEmpty { root.rootBinding = binding(folder, at: location) }
        return root
    }
}

extension ShareDestination {
    // The device root is fixed, but its children are replaceable. Keep
    // their identities separate from those of user-granted Files folders.
    var directoryGrant: Data? {
        location == .local ? Data("Wharf.device".utf8) : rootBinding
    }

    /// Structural checks only. Also verify directory identity at use time.
    func belongs(to root: ShareDestination) -> Bool {
        guard !isTelegram, chatTitle == nil, location == root.location, kind == root.kind,
              placeName == root.placeName, startFolder == root.startFolder,
              rootBinding == root.rootBinding, location == .local || rootBinding != nil,
              folders.allSatisfy({ NameRules.problem(for: $0) == nil }) else { return false }
        if case .folder = location, pickedDirectory == nil { return false }
        if location == .local, path.isEmpty != (pickedDirectory == nil) { return false }
        return path.utf8.elementsEqual(folders.joined(separator: "/").utf8)
    }
}

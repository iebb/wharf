import CryptoKit
import Darwin
import Foundation

/// A comparison token, not an access grant. Only capture inside an already
/// authorized Files operation; never resolve a bookmark or read a file here.
struct PickedDirectoryBinding: Codable, Hashable, Sendable {
    private let digest: Data

    static func capture(root: URL, directory: String, grant: Data) -> Self? {
        guard root.isFileURL, (root.host ?? "").isEmpty, !grant.isEmpty,
              let volume = try? root.resourceValues(forKeys: [.volumeIsLocalKey, .volumeSupportsPersistentIDsKey]),
              volume.volumeIsLocal == true, volume.volumeSupportsPersistentIDs == true else { return nil }
        let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        var fd = Darwin.open(root.path, flags)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        // Include every ancestor and the exact spelling, not just the last
        // component. Directory ctime/mtime would expire on our own first write.
        var bytes = grant
        var device: dev_t?
        func appendIdentity(_ name: String) -> Bool {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  info.st_ino != 0, info.st_nlink != 0, info.st_birthtimespec.tv_sec > 0,
                  device == nil || info.st_dev == device else { return false }
            device = info.st_dev
            bytes.append(contentsOf: "\0\(name)\0\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)".utf8)
            return true
        }
        guard appendIdentity("") else { return nil }
        if !directory.isEmpty {
            for part in directory.split(separator: "/", omittingEmptySubsequences: false) {
                let name = String(part)
                guard NameRules.problem(for: name) == nil else { return nil }
                let next = WharfOpenLocalChild(fd, name, flags)
                guard next >= 0 else { return nil }
                Darwin.close(fd)
                fd = next
                guard appendIdentity(name) else { return nil }
            }
        }
        return Self(digest: Data(SHA256.hash(data: bytes)))
    }
}

/// Only for this write, inside the caller's existing scope. Never resolve a
/// bookmark on the engine queue or replace the selection with a new snapshot.
struct PickedDirectoryProof: Sendable {
    let root: URL
    let directory: String
    let grant: Data
    let selected: PickedDirectoryBinding
    let failure: any Error
    // A share can wait on the engine queue while Wharf relinks the folder.
    // Read only the publication here; never acquire a new grant at dispatch.
    var publishedFolder: (id: UUID, load: @Sendable () -> SharedPlaces)?

    func verify(_ destination: EngineSpec) throws {
        if let publishedFolder {
            let places = publishedFolder.load()
            guard let folder = places.folders.first(where: { $0.id == publishedFolder.id }),
                  places.destination(for: folder).rootBinding == grant else { throw failure }
        }
        var target = root
        for part in directory.split(separator: "/") {
            target.append(path: String(part), directoryHint: .isDirectory)
        }
        guard destination.kind == "local", destination.root.utf8.elementsEqual(target.path.utf8),
              PickedDirectoryBinding.capture(root: root, directory: directory, grant: grant) == selected else {
            throw failure
        }
    }
}

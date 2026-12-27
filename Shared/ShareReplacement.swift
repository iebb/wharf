import Darwin
import Foundation

/// Consent is for the exact local entry shown by this conflict, not a name
/// found earlier in the batch. This value never leaves the current attempt.
struct ShareReplacement: Equatable {
    struct Changed: Error {}

    let directory: URL
    let name: String
    let localFile: LocalTransferVersion

    enum Collision {
        case file(ShareReplacement)
        case folder
        case reserved
        case unverified

        var approval: ShareReplacement? {
            if case .file(let file) = self { return file }
            return nil
        }

        var detail: String? {
            switch self {
            case .folder: String(localized: "A folder already uses this name.")
            case .reserved: String(localized: "Another file in this selection has the same name.")
            case .file, .unverified: nil
            }
        }
    }

    static func inspect(_ name: String, in directory: URL?) -> Collision {
        // A regular-file stat alone would accept an alias on a case-insensitive volume.
        guard let directory, directory.isFileURL, NameRules.problem(for: name) == nil,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              entries.contains(where: { $0.utf8.elementsEqual(name.utf8) }) else { return .unverified }
        let target = directory.appending(path: name, directoryHint: .notDirectory)
        var info = stat()
        let found = target.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.lstat(path, &info) == 0
        }
        guard found else { return .unverified }
        let type = info.st_mode & mode_t(S_IFMT)
        if type == mode_t(S_IFDIR) { return .folder }
        guard type == mode_t(S_IFREG) else { return .unverified }
        let identity = DownloadFileIdentity(device: info.st_dev, inode: info.st_ino,
                                            changedSeconds: Int64(info.st_ctimespec.tv_sec),
                                            changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
        let version = LocalTransferVersion(identity: identity, size: info.st_size,
                                           modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                                           modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec))
        return .file(ShareReplacement(directory: directory, name: name, localFile: version))
    }

    func verify(_ name: String, in directory: URL?) throws {
        guard self.name.utf8.elementsEqual(name.utf8), Self.inspect(name, in: directory).approval == self else {
            throw Changed()
        }
    }
}

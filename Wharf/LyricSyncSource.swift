import AVFoundation
import Foundation

nonisolated struct LyricSyncSource: Sendable {
    let recording: SyncedLyricsStore.Recording
    let audio: URL
    let duration: Double

    // Device and model limits apply to a new analysis, never to reopening a save.
    var canAnalyze: Bool { HyperSyncAudio.accepts(duration: duration) }

    /// Only the same app-owned location and exact engine directory used for
    /// playback may authorize a change. For rename, pass the new sibling name;
    /// nil means delete or replace. External folders can also be "local".
    static func prepareChange(location: LocationRef, path: String, root: URL, spec: EngineSpec,
                              renamedTo: String? = nil, in store: SyncedLyricsStore) -> SyncedLyricsStore.LocalChange? {
        guard location == .local, spec.kind == "local", root.isFileURL, root.host?.isEmpty != false,
              DownloadDestination.isRelativePath(path) else { return nil }
        let file = FileRef(location: location, directory: (path as NSString).deletingLastPathComponent,
                           name: (path as NSString).lastPathComponent, size: nil)
        // A saved track may have an intermediate name with no audio extension.
        guard file.path.utf8.elementsEqual(path.utf8),
              spec.root.utf8.elementsEqual(root.appending(path: path, directoryHint: .notDirectory)
                .deletingLastPathComponent().path.utf8) else { return nil }
        return store.prepareLocalChange(root: root, path: path, renamedTo: renamedTo)
    }

    /// Check the request actually dispatched, not just the conflict sheet. Swift
    /// String equality alone would allow canonically equivalent spellings.
    static func prepareReplacement(_ request: EngineRequest, target: TransferTarget, approval: TransferReplacement,
                                   root: URL, in store: SyncedLyricsStore) -> SyncedLyricsStore.LocalChange? {
        guard target.location == .local, approval.target.location == .local,
              approval.target.directory.utf8.elementsEqual(target.directory.utf8),
              approval.target.name.utf8.elementsEqual(target.name.utf8),
              request.op == "transferStart", request.replace == true, request.action == "copy" || request.action == "move",
              let spec = request.dst, let name = request.dstPath, name.utf8.elementsEqual(target.name.utf8),
              DownloadDestination.isComponent(name) else { return nil }
        let path = target.directory.isEmpty ? name : target.directory + "/" + name
        // Download resolves Apple's container prefix; never resolve a link in the library.
        var base = root
        if root.isFileURL, root.host?.isEmpty != false, spec.root.hasPrefix("/private/"),
           root.path.hasPrefix("/var/") || root.path.hasPrefix("/tmp/") {
            base = URL(fileURLWithPath: "/private" + root.path, isDirectory: true)
        }
        guard let change = prepareChange(location: target.location, path: path, root: base, spec: spec, in: store),
              change.version == stamp(approval.localFile) else { return nil }
        return change
    }

    private static func stamp(_ version: LocalTransferVersion) -> SyncedLyricsStore.Version {
        let identity = version.identity
        return .local(device: identity.device, inode: identity.inode, size: version.size,
                      changedSeconds: identity.changedSeconds, changedNanoseconds: identity.changedNanoseconds,
                      modifiedSeconds: version.modifiedSeconds, modifiedNanoseconds: version.modifiedNanoseconds)
    }

    /// Only the already-open, unprotected player asset can supply the audio URL.
    /// A local engine alone could also mean an external folder or the share inbox.
    @concurrent static func local(_ file: FileRef, root: URL, spec: EngineSpec, version: LocalTransferVersion,
                                  asset: AVURLAsset, duration: Double) async -> Self? {
        guard spec.kind == "local", HistoryFile.kind(file) == .music, file.musicScope == nil, file.audio == nil,
              file.size == nil || file.size == version.size, duration.isFinite, duration > 0,
              root.isFileURL, root.host?.isEmpty != false else { return nil }
        let audio = asset.url
        let expected = root.appending(path: file.path, directoryHint: .notDirectory)
        guard audio.isFileURL, audio.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8),
              spec.root.utf8.elementsEqual(expected.deletingLastPathComponent().path.utf8),
              !Task.isCancelled, (try? await asset.loadTracks(withMediaType: .video).isEmpty) == true,
              (try? await asset.loadTracks(withMediaType: .audio).isEmpty) == false, !Task.isCancelled else { return nil }

        let stamp = Self.stamp(version)
        // Rewalk every component without following links, both after the asset
        // probes and on each store operation. Never adopt a replacement's version.
        let currentVersion: @Sendable () -> SyncedLyricsStore.Version? = {
            HistoryFile.version(file, root: root) == version ? stamp : nil
        }
        guard stamp.valid, currentVersion() != nil else { return nil }
        let recording = SyncedLyricsStore.Recording(scope: SyncedLyricsStore.localScope, id: file.path, version: stamp,
                                                    currentVersion: currentVersion)
        return Self(recording: recording, audio: audio, duration: duration)
    }
}

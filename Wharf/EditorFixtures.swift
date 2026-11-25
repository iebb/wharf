#if DEBUG
import Foundation

/// Sample files for simulator checks of the editor. Debug builds only, and
/// only when launched with WHARF_UI_FIXTURES=1.
enum EditorFixtures {
    static func install(in root: URL) {
        let folder = root.appendingPathComponent("Editor samples", isDirectory: true)
        defer { installLocked(in: folder) }
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files: [String: String] = [
            "TransferQueue.swift": """
            import Foundation

            /// Runs copies one at a time and reports progress.
            struct TransferQueue {
                var pending: [String] = []
                private(set) var completed = 0

                mutating func enqueue(_ name: String) {
                    // Keep the order the user chose.
                    pending.append(name)
                }

                mutating func next() -> String? {
                    guard !pending.isEmpty else { return nil }
                    completed += 1
                    return pending.removeFirst()
                }
            }

            let queue = TransferQueue(pending: ["notes.md", "report.json"])
            print("Waiting: \\(queue.pending.count)")

            """,
            "sync.py": """
            # Mirror a folder listing to a JSON report.
            import json
            from pathlib import Path

            def summarize(folder: Path) -> dict:
                files = [p for p in folder.iterdir() if p.is_file()]
                return {"count": len(files), "bytes": sum(p.stat().st_size for p in files)}

            if __name__ == "__main__":
                print(json.dumps(summarize(Path(".")), indent=2))

            """,
            "settings.json": """
            {
              "name": "Studio NAS",
              "port": 445,
              "readOnly": false,
              "shares": ["Projects", "Media"],
              "retry": null
            }

            """,
            "README.md": """
            # Wharf samples

            Files for checking the **editor** on this device.

            - `TransferQueue.swift`
            - `sync.py`

            ```json
            {"ok": true}
            ```

            """,
        ]
        for (name, text) in files {
            try? Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
    }

    /// A file without write permission, so the read-only state is reachable.
    private static func installLocked(in folder: URL) {
        let url = folder.appendingPathComponent("Locked notes.txt")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? Data("This file is read-only on this device.\n".utf8).write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    }

    /// With WHARF_EDITOR_FAIL_SAVE=1, every editor save fails as a timeout
    /// would, so the failed-save prompt is reachable in the simulator.
    @MainActor
    static func textIO(_ io: TextFileIO) -> TextFileIO {
        ProcessInfo.processInfo.environment["WHARF_EDITOR_FAIL_SAVE"] == "1" ? FailingWrites(base: io) : io
    }

    @MainActor
    private final class FailingWrites: TextFileIO {
        let base: TextFileIO
        init(base: TextFileIO) { self.base = base }
        func read(_ id: EditorDocumentID, maxBytes: Int64) async throws -> RemoteText {
            try await base.read(id, maxBytes: maxBytes)
        }
        func write(_ id: EditorDocumentID, data: Data, expected: FileVersion?, replace: Bool, createOnly: Bool) async throws -> SavedText {
            throw EngineFailure(code: "timeout", message: "Simulated timeout", data: nil)
        }
    }

    /// With WHARF_EDITOR_CHANGE_AFTER_OPEN=1, a local file opened in the editor
    /// is changed on disk a few seconds later, as another app would. This makes
    /// the save-conflict prompt reachable in the simulator.
    @MainActor
    static func changeAfterOpenIfRequested(_ id: EditorDocumentID, model: AppModel) {
        guard ProcessInfo.processInfo.environment["WHARF_EDITOR_CHANGE_AFTER_OPEN"] == "1",
              case .local = id.location,
              let spec = try? model.spec(for: id.location, directory: id.directory) else { return }
        let url = URL(fileURLWithPath: spec.root).appendingPathComponent(id.name)
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("\n// Changed in another app.\n".utf8))
            try? handle.close()
        }
    }
}
#endif

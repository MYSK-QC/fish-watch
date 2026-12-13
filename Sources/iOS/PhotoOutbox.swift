import Foundation

struct PhotoOutbox {
    let directory: URL

    static var local: PhotoOutbox {
        PhotoOutbox(directory: URL.applicationSupportDirectory.appendingPathComponent("FishWatchPhotoOutbox", isDirectory: true))
    }

    func put(_ jpeg: Data, id: UUID) throws {
        guard OutgoingPhoto.validJPEG(jpeg) else { throw ChatError(message: "照片无法保存，请重新选择。") }
        var dir = directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        #if os(iOS)
        try jpeg.write(to: location(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try jpeg.write(to: location(id), options: .atomic)
        #endif
    }

    func get(_ id: UUID) -> Data? {
        let file = location(id)
        guard let v = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              v.isRegularFile == true, v.isSymbolicLink != true,
              let count = v.fileSize, (4...OutgoingPhoto.maxBytes).contains(count),
              let bytes = try? Data(contentsOf: file), OutgoingPhoto.validJPEG(bytes) else { return nil }
        return bytes
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: location(id))
    }

    // Keep recently resolved files until the persisted conversation has survived a restart.
    // Never expire photos which still have a pending message, regardless of age.
    func prune(keeping pending: Set<UUID>, now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return }
        for file in items where file.pathExtension == "jpg" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !pending.contains(id),
                  let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true,
                  let timestamp = v.contentModificationDate, now.timeIntervalSince(timestamp) >= 86_400 else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func location(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased()).appendingPathExtension("jpg")
    }
}

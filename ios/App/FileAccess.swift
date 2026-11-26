import Foundation
import Photos

/// Persists security-scoped bookmarks for files opened or saved via Apple's Files sheets
/// so edits write back cleanly in place via `NSFileCoordinator` (including iCloud Drive)
/// and Recent files remain accessible across app launches.
final class FileAccess {
    static let shared = FileAccess()

    private let lock = NSLock()
    private var urls: [String: URL] = [:]
    private let key = "PDFCraftFileBookmarks"
    private let orderKey = "PDFCraftFileBookmarkOrder"
    private let limit = 60

    func restore() {
        let defaults = UserDefaults.standard
        guard let stored = defaults.dictionary(forKey: key) as? [String: Data] else { return }
        let order = defaults.stringArray(forKey: orderKey) ?? []
        var restored = 0
        var fresh: [String: Data] = [:]
        var freshOrder: [String] = []
        for path in order.reversed().prefix(limit).reversed() {
            guard let data = stored[path] else { continue }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                continue
            }
            _ = url.startAccessingSecurityScopedResource()
            lock.lock()
            urls[url.path] = url
            lock.unlock()
            let renewed = (stale ? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)) : nil) ?? data
            fresh[url.path] = renewed
            freshOrder.append(url.path)
            restored += 1
        }
        defaults.set(fresh, forKey: key)
        defaults.set(freshOrder, forKey: orderKey)
        pdfcraftLog("file access: \(restored) bookmarked file(s) restored")
    }

    func remember(_ url: URL) {
        _ = url.startAccessingSecurityScopedResource()
        lock.lock()
        urls[url.path] = url
        lock.unlock()
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            pdfcraftLog("file access: bookmark unavailable for \(url.lastPathComponent)")
            return
        }
        let defaults = UserDefaults.standard
        var stored = (defaults.dictionary(forKey: key) as? [String: Data]) ?? [:]
        var order = defaults.stringArray(forKey: orderKey) ?? []
        order.removeAll { $0 == url.path }
        order.append(url.path)
        stored[url.path] = data
        while order.count > limit {
            let old = order.removeFirst()
            stored[old] = nil
        }
        defaults.set(stored, forKey: key)
        defaults.set(order, forKey: orderKey)
    }

    func prepareForReading(_ url: URL) {
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: &error) { _ in }
        if let e = error {
            pdfcraftLog("file access: prepare failed for \(url.lastPathComponent): \(e.localizedDescription)")
        }
    }

    func write(path: String, data: Data) -> Bool {
        lock.lock()
        let known = urls[path]
        lock.unlock()
        let url = known ?? URL(fileURLWithPath: path)
        var coordinationError: NSError?
        var written = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do {
                try data.write(to: target, options: .atomic)
                written = true
            } catch {
                pdfcraftLog("file access: write failed for \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if let e = coordinationError {
            pdfcraftLog("file access: coordination error for \(url.lastPathComponent): \(e.localizedDescription)")
        }
        return written
    }
}

/// Saves exported image assets to the user's Photos library cleanly with add-only permission.
final class PhotosExport {
    static let shared = PhotosExport()

    func saveImageData(_ data: Data, fileName: String, completion: @escaping (Bool, String?) -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFCraftPhotos-\(UUID().uuidString)", isDirectory: true)
        let url = folder.appendingPathComponent((fileName as NSString).lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            completion(false, error.localizedDescription)
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                try? FileManager.default.removeItem(at: folder)
                DispatchQueue.main.async {
                    completion(false, "Allow PDFCraft to add photos in Settings > PDFCraft > Photos.")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }) { ok, error in
                try? FileManager.default.removeItem(at: folder)
                DispatchQueue.main.async {
                    completion(ok, error?.localizedDescription)
                }
            }
        }
    }
}

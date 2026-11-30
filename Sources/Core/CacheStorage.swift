// SPDX-License-Identifier: GPL-3.0-only
// Ported from hongguo-android CacheStorage.kt for iOS temporary caches.
import Foundation

enum CacheCategory: String, CaseIterable, Sendable {
    case media, image, updates
}

struct CacheSnapshot: Equatable, Sendable {
    var mediaBytes: Int64 = 0
    var imageBytes: Int64 = 0
    var updatesBytes: Int64 = 0

    var totalBytes: Int64 {
        max(0, mediaBytes) + max(0, imageBytes) + max(0, updatesBytes)
    }

    func bytes(for category: CacheCategory) -> Int64 {
        switch category {
        case .media: return max(0, mediaBytes)
        case .image: return max(0, imageBytes)
        case .updates: return max(0, updatesBytes)
        }
    }
}

/// Measures and clears only temporary cache locations; never touches favorites, history, preferences, or account files.
enum CacheStorage {
    static var defaultUpdatesDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HongguoUpdates-v1", isDirectory: true)
    }

    /// Recursively sums regular-file byte lengths inside `directory`, ignoring symlinks.
    static func directorySize(at directory: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else { return 0 }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: []) else {
            return 0
        }
        var total: Int64 = 0
        for child in children {
            let values = try? child.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                total += directorySize(at: child)
            } else if values?.isRegularFile == true {
                total += Int64(max(0, values?.fileSize ?? 0))
            }
        }
        return total
    }

    /// Deletes all entries inside `directory` without removing `directory` itself or traversing symlinks.
    static func deleteChildren(of directory: URL) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else { return }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey]
        guard let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: []) else {
            return
        }
        for child in children {
            let values = try? child.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true {
                try? fm.removeItem(at: child)
                continue
            }
            if values?.isDirectory == true {
                deleteChildren(of: child)
            }
            try? fm.removeItem(at: child)
        }
    }

    static func measure(
        measureMedia: () async -> Int64,
        measureImage: () async -> Int64,
        updatesDirectory: URL = defaultUpdatesDirectory
    ) async -> CacheSnapshot {
        let media = max(0, await measureMedia())
        let image = max(0, await measureImage())
        let updates = await Task.detached(priority: .utility) {
            directorySize(at: updatesDirectory)
        }.value
        return CacheSnapshot(mediaBytes: media, imageBytes: image, updatesBytes: updates)
    }

    static func clear(
        _ category: CacheCategory,
        allowUpdatesCleanup: Bool = true,
        clearMedia: () async throws -> Void,
        clearImage: () async -> Void,
        updatesDirectory: URL = defaultUpdatesDirectory,
        measureMedia: () async -> Int64,
        measureImage: () async -> Int64
    ) async throws -> CacheSnapshot {
        switch category {
        case .media:
            try await clearMedia()
        case .image:
            await clearImage()
        case .updates:
            if allowUpdatesCleanup {
                await Task.detached(priority: .utility) {
                    deleteChildren(of: updatesDirectory)
                }.value
            }
        }
        return await measure(measureMedia: measureMedia, measureImage: measureImage, updatesDirectory: updatesDirectory)
    }

    static func clearAll(
        allowUpdatesCleanup: Bool = true,
        clearMedia: () async throws -> Void,
        clearImage: () async -> Void,
        updatesDirectory: URL = defaultUpdatesDirectory,
        measureMedia: () async -> Int64,
        measureImage: () async -> Int64
    ) async throws -> CacheSnapshot {
        try await clearMedia()
        await clearImage()
        if allowUpdatesCleanup {
            await Task.detached(priority: .utility) {
                deleteChildren(of: updatesDirectory)
            }.value
        }
        return await measure(measureMedia: measureMedia, measureImage: measureImage, updatesDirectory: updatesDirectory)
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let safe = max(0, bytes)
        let kb: Int64 = 1024
        let mb: Int64 = 1024 * 1024
        let gb: Int64 = 1024 * 1024 * 1024
        if safe == 0 { return "0 B" }
        if safe < kb { return "\(safe) B" }
        if safe < mb { return "\(safe / kb) KB" }
        if safe < gb {
            return String(format: "%.1f MB", locale: Locale(identifier: "en_US_POSIX"), Double(safe) / Double(mb))
        }
        return String(format: "%.2f GB", locale: Locale(identifier: "en_US_POSIX"), Double(safe) / Double(gb))
    }
}

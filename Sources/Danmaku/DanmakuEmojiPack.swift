// SPDX-License-Identifier: GPL-3.0-only
// Runtime loader for the official ByteDance/Douyin emoticon CDN archive (Option A).
// No proprietary image assets are bundled in the repository; the archive is fetched on demand
// when danmaku is enabled, unpacked atomically into Caches, and falls back to Unicode emoji
// whenever offline or for platform-exclusive codes absent from the archive.
import Foundation
import zlib

final class DanmakuEmojiPack: @unchecked Sendable {
    static let packID = "emoji_bdao_sdk_20220630"
    static let packURL = URL(string: "https://p6-webcast.douyinpic.com/obj/webcast/short_video/emoji_bdao_sdk_20220630.zip")!
    static let didUpdateNotification = Notification.Name("DanmakuEmojiPackDidUpdate")

    static let shared = DanmakuEmojiPack()

    /// Exact semantic aliases from the platform's own emoticon sets pointing to icons present in the CDN archive.
    static let aliases: [String: String] = [
        "狗头": "看",
        "doge": "看",
        "吃瓜": "吃瓜群众",
        "送花": "玫瑰",
        "鲜花": "玫瑰",
        "哭": "大哭",
        "泪": "流泪",
        "怒": "发怒",
        "生气": "发怒",
        "什么": "what",
        "点赞": "赞",
        "抱抱": "求抱抱",
        "拜拜": "再见",
        "捂嘴笑": "偷笑",
        "猪": "猪头",
        "心疼": "伤心",
    ]

    typealias Fetcher = @Sendable (URL) async throws -> Data

    private static let maxArchiveBytes = 2 * 1024 * 1024
    private static let maxEntryCount = 512
    private static let maxSingleEntryBytes = 256 * 1024
    private static let maxTotalExtractedBytes = 4 * 1024 * 1024
    private static let retryCooldownSeconds: TimeInterval = 60
    private static let readyMarker = ".ready"
    private static let plistName = "emoticon.plist"
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    private let rootDirectory: URL
    private let fetcher: Fetcher
    private let postUpdate: @Sendable () -> Void
    private let lock = NSLock()

    private var mapping: [String: String] = [:]
    private var pngCache: [String: Data] = [:]
    private var packDirectory: URL?
    private var loaded = false
    private var loading = false
    private var lastFailureAt: TimeInterval = -1

    init(cacheDirectory: URL? = nil,
         fetcher: Fetcher? = nil,
         postUpdate: (@Sendable () -> Void)? = nil) {
        if let cacheDirectory {
            self.rootDirectory = cacheDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.rootDirectory = caches.appendingPathComponent("HongguoDanmakuEmoji-v1", isDirectory: true)
        }
        self.fetcher = fetcher ?? { url in try await Self.defaultFetch(url) }
        self.postUpdate = postUpdate ?? {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
            }
        }
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loaded && !mapping.isEmpty
    }

    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return mapping.count
    }

    /// Resolves a lower-cased bracket code (without brackets) to an archive image key if available.
    func imageName(for normalizedCode: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard loaded else { return nil }
        if let direct = mapping[normalizedCode] { return direct }
        if let canonical = Self.aliases[normalizedCode], let aliased = mapping[canonical] { return aliased }
        return nil
    }

    /// Reads PNG bytes for an image key previously returned by `imageName(for:)`.
    func pngData(for imageName: String) -> Data? {
        lock.lock()
        if let cached = pngCache[imageName] {
            lock.unlock()
            return cached
        }
        let dir = packDirectory
        lock.unlock()

        guard let dir else { return nil }
        let fileURL = dir.appendingPathComponent("\(imageName)@2x.png")
        guard let data = try? Data(contentsOf: fileURL), data.starts(with: Self.pngSignature) else { return nil }

        lock.lock()
        pngCache[imageName] = data
        lock.unlock()
        return data
    }

    /// Triggers asynchronous disk-load / one-time CDN download without blocking the caller.
    func prepareIfNeeded() {
        let shouldStart: Bool = {
            lock.lock()
            defer { lock.unlock() }
            if loaded || loading { return false }
            let now = ProcessInfo.processInfo.systemUptime
            if lastFailureAt >= 0, now - lastFailureAt < Self.retryCooldownSeconds { return false }
            loading = true
            return true
        }()
        guard shouldStart else { return }
        Task.detached(priority: .utility) { [self] in
            _ = await self.performPrepare()
        }
    }

    /// Awaitable loader used by tests and explicit prewarming.
    @discardableResult
    func prepare() async -> Bool {
        let state: (alreadyLoaded: Bool, shouldRun: Bool) = {
            lock.lock()
            defer { lock.unlock() }
            if loaded { return (true, false) }
            if loading { return (false, false) }
            loading = true
            return (false, true)
        }()
        if state.alreadyLoaded { return true }
        guard state.shouldRun else { return isReady }
        return await performPrepare()
    }

    private func performPrepare() async -> Bool {
        let targetDir = rootDirectory.appendingPathComponent(Self.packID, isDirectory: true)
        if let index = Self.loadUnpackedIndex(from: targetDir) {
            activate(index: index, directory: targetDir)
            return true
        }
        do {
            let archive = try await fetcher(Self.packURL)
            guard !archive.isEmpty, archive.count <= Self.maxArchiveBytes else {
                markFailed()
                return false
            }
            let index = try Self.unpackArchive(archive, into: targetDir, root: rootDirectory)
            activate(index: index, directory: targetDir)
            return true
        } catch {
            markFailed()
            return false
        }
    }

    private func activate(index: [String: String], directory: URL) {
        lock.lock()
        mapping = index
        packDirectory = directory
        pngCache.removeAll(keepingCapacity: true)
        loaded = true
        loading = false
        lastFailureAt = -1
        lock.unlock()
        postUpdate()
    }

    private func markFailed() {
        lock.lock()
        loading = false
        lastFailureAt = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    private static func defaultFetch(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private static func loadUnpackedIndex(from directory: URL) -> [String: String]? {
        let fm = FileManager.default
        let marker = directory.appendingPathComponent(readyMarker)
        let plistURL = directory.appendingPathComponent(plistName)
        guard fm.fileExists(atPath: marker.path),
              let plistData = try? Data(contentsOf: plistURL),
              let raw = parseEmoticonPlist(plistData),
              !raw.isEmpty else {
            return nil
        }
        var verified: [String: String] = [:]
        verified.reserveCapacity(raw.count)
        for (code, image) in raw {
            let fileURL = directory.appendingPathComponent("\(image)@2x.png")
            if fm.fileExists(atPath: fileURL.path) {
                verified[code] = image
            }
        }
        return verified.isEmpty ? nil : verified
    }

    private static func unpackArchive(_ archive: Data, into targetDir: URL, root: URL) throws -> [String: String] {
        let entries = try MiniZip.extract(archive,
                                          maxEntries: maxEntryCount,
                                          maxEntryBytes: maxSingleEntryBytes,
                                          maxTotalBytes: maxTotalExtractedBytes)
        guard let plistData = entries[plistName],
              let parsed = parseEmoticonPlist(plistData),
              !parsed.isEmpty else {
            throw URLError(.cannotDecodeContentData)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try plistData.write(to: staging.appendingPathComponent(plistName), options: .atomic)

        var writtenImages = Set<String>()
        var verified: [String: String] = [:]
        verified.reserveCapacity(parsed.count)
        for (code, image) in parsed {
            guard isSafeImageKey(image) else { continue }
            let fileName = "\(image)@2x.png"
            let bundlePath = "Emoticons.bundle/\(fileName)"
            if !writtenImages.contains(image) {
                guard let png = entries[bundlePath] ?? entries[fileName],
                      png.starts(with: pngSignature) else { continue }
                try png.write(to: staging.appendingPathComponent(fileName), options: .atomic)
                writtenImages.insert(image)
            }
            verified[code] = image
        }
        guard !verified.isEmpty else { throw URLError(.cannotDecodeContentData) }
        try Data("ok\n".utf8).write(to: staging.appendingPathComponent(readyMarker), options: .atomic)

        if fm.fileExists(atPath: targetDir.path) {
            try? fm.removeItem(at: targetDir)
        }
        do {
            try fm.moveItem(at: staging, to: targetDir)
        } catch {
            // Concurrent extraction may have won the race; fall back to verifying targetDir.
            if let existing = loadUnpackedIndex(from: targetDir) { return existing }
            throw error
        }
        return verified
    }

    /// Parses the archive's `emoticon.plist` (`[{ "emoticons": [{ "desc": "...", "image": "..." }] }]`).
    static func parseEmoticonPlist(_ data: Data) -> [String: String]? {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let groups = object as? [[String: Any]] else {
            return nil
        }
        var result: [String: String] = [:]
        for group in groups {
            guard let list = group["emoticons"] as? [[String: Any]] else { continue }
            for item in list {
                guard let image = (item["image"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      isSafeImageKey(image) else { continue }
                for key in ["desc", "show_name"] {
                    if let raw = (item[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !raw.isEmpty {
                        let code = raw.lowercased()
                        if result[code] == nil { result[code] = image }
                    }
                }
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func isSafeImageKey(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) ||
            (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
            (scalar.value >= 0x61 && scalar.value <= 0x7A) ||
            scalar == "_" || scalar == "-"
        }
    }
}

/// Minimal dependency-free ZIP reader (Central Directory, STORE + raw DEFLATE via system zlib).
enum MiniZip {
    enum ZipError: Error {
        case invalidArchive
        case unsupportedMethod
        case limitExceeded
        case corruptEntry
    }

    static func extract(_ data: Data,
                        maxEntries: Int,
                        maxEntryBytes: Int,
                        maxTotalBytes: Int) throws -> [String: Data] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw ZipError.invalidArchive }

        // Locate End of Central Directory (0x06054b50) from the tail (comment max 65535 bytes).
        let minOffset = max(0, bytes.count - 65557)
        var eocd = -1
        var cursor = bytes.count - 22
        while cursor >= minOffset {
            if u32(bytes, cursor) == 0x06054B50 {
                let commentLen = Int(u16(bytes, cursor + 20))
                if cursor + 22 + commentLen == bytes.count {
                    eocd = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard eocd >= 0 else { throw ZipError.invalidArchive }

        let totalEntries = Int(u16(bytes, eocd + 10))
        let cdSize = Int(u32(bytes, eocd + 12))
        let cdOffset = Int(u32(bytes, eocd + 16))
        guard totalEntries <= maxEntries,
              cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= bytes.count else {
            throw ZipError.limitExceeded
        }

        var entries: [String: Data] = [:]
        entries.reserveCapacity(totalEntries)
        var totalExtracted = 0
        var pos = cdOffset

        for _ in 0..<totalEntries {
            guard pos + 46 <= cdOffset + cdSize, u32(bytes, pos) == 0x02014B50 else {
                throw ZipError.invalidArchive
            }
            let method = u16(bytes, pos + 10)
            let expectedCRC = u32(bytes, pos + 16)
            let compressedSize = Int(u32(bytes, pos + 20))
            let uncompressedSize = Int(u32(bytes, pos + 24))
            let nameLen = Int(u16(bytes, pos + 28))
            let extraLen = Int(u16(bytes, pos + 30))
            let commentLen = Int(u16(bytes, pos + 32))
            let localOffset = Int(u32(bytes, pos + 42))
            let nextPos = pos + 46 + nameLen + extraLen + commentLen
            guard nextPos <= cdOffset + cdSize else { throw ZipError.invalidArchive }

            let name = String(bytes: bytes[(pos + 46)..<(pos + 46 + nameLen)], encoding: .utf8) ?? ""
            pos = nextPos

            if name.isEmpty || name.hasSuffix("/") || name.hasPrefix("__MACOSX/") ||
                name.contains("/._") || name.hasPrefix("._") || name.contains("..") {
                continue
            }
            guard uncompressedSize <= maxEntryBytes else { throw ZipError.limitExceeded }
            totalExtracted += uncompressedSize
            guard totalExtracted <= maxTotalBytes else { throw ZipError.limitExceeded }

            guard localOffset >= 0, localOffset + 30 <= bytes.count, u32(bytes, localOffset) == 0x04034B50 else {
                throw ZipError.invalidArchive
            }
            let localNameLen = Int(u16(bytes, localOffset + 26))
            let localExtraLen = Int(u16(bytes, localOffset + 28))
            let payloadStart = localOffset + 30 + localNameLen + localExtraLen
            let payloadEnd = payloadStart + compressedSize
            guard payloadStart >= 0, payloadEnd <= bytes.count else { throw ZipError.invalidArchive }

            let output: Data
            if method == 0 {
                guard compressedSize == uncompressedSize else { throw ZipError.corruptEntry }
                output = Data(bytes[payloadStart..<payloadEnd])
            } else if method == 8 {
                output = try inflateRaw(bytes, start: payloadStart, length: compressedSize, expectedSize: uncompressedSize)
            } else {
                throw ZipError.unsupportedMethod
            }
            guard output.count == uncompressedSize else { throw ZipError.corruptEntry }
            let actualCRC = output.withUnsafeBytes { raw -> UInt32 in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(zlib.crc32(0, base, uInt(output.count)))
            }
            guard actualCRC == expectedCRC else { throw ZipError.corruptEntry }
            entries[name] = output
        }
        return entries
    }

    private static func inflateRaw(_ source: [UInt8], start: Int, length: Int, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ZipError.corruptEntry
        }
        defer { inflateEnd(&stream) }

        var out = Data(count: expectedSize)
        let status: Int32 = source.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                guard let inBase = inBuf.baseAddress, let outBase = outBuf.baseAddress else { return Z_DATA_ERROR }
                stream.next_in = UnsafeMutablePointer(mutating: inBase.advanced(by: start).assumingMemoryBound(to: Bytef.self))
                stream.avail_in = uInt(length)
                stream.next_out = outBase.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(expectedSize)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, Int(stream.total_out) == expectedSize else {
            throw ZipError.corruptEntry
        }
        return out
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) |
        (UInt32(bytes[offset + 1]) << 8) |
        (UInt32(bytes[offset + 2]) << 16) |
        (UInt32(bytes[offset + 3]) << 24)
    }
}

//
//  LinkIdentityPeek.swift
//  AltStore
//
//  Ann's fork (2026-12-16): a copied/clipboard IPA
//  link carries no identity, so the download used to
//  paint a temporary card next to the installed app's
//  own row — the same app twice, and the row's pill
//  could still start a refresh alongside the
//  download. Ann's rule: 不要重复画卡片. So before
//  (in parallel with) the download, peek at the
//  package identity with HTTP Range requests: an IPA
//  is a zip, its central directory sits at the end
//  of the file, and Payload/*.app/Info.plist is a
//  small entry — a few tens of KB identify the app
//  without downloading the whole package. The peeked
//  identity is for card matching/display only, never
//  registered with Apple; the real bundle ID read
//  from the downloaded package still wins
//  (reconcileLinkJobs). Any failure — server without
//  Range support, odd structure, timeout — returns
//  nil silently and the caller falls back to Ann's
//  cardless top-bar-only download.
//

import Foundation
import Compression
import SideSign

enum LinkIdentityPeek
{
    struct Identity
    {
        var bundleID: String
        var name: String?
        var version: String?
    }

    // Whole peek budget: it runs beside the download,
    // so it must never hold the card decision hostage.
    private static let deadline: TimeInterval = 5
    // Caps: a hostile or broken server must not make
    // us buffer a whole package in memory.
    private static let tailLimit = 64 * 1024 + 22
    private static let directoryLimit = 8 * 1024 * 1024
    private static let plistLimit = 1024 * 1024

    static func peek(url: URL) async -> Identity?
    {
        let start = Date()
        func remaining() -> TimeInterval { Self.deadline - Date().timeIntervalSince(start) }

        // 1. File tail: holds the end-of-central-
        //    directory record, and for small packages
        //    the directory (or the whole file) too.
        guard remaining() > 0,
              let tail = await Self.fetchRange(url: url, range: "bytes=-\(Self.tailLimit)",
                                               limit: Self.tailLimit, timeout: remaining()),
              let eocd = Self.findEndOfCentralDirectory(in: tail.data)
        else { return nil }

        var directoryOffset = eocd.directoryOffset
        var directorySize = eocd.directorySize
        var totalSize = tail.totalSize

        // Zip64: real values live in the zip64 record
        // just before the locator that precedes EOCD.
        if eocd.isZip64
        {
            guard let locatorOffset = eocd.zip64LocatorOffset,
                  remaining() > 0,
                  let record = await Self.fetchRange(url: tail.finalURL,
                                                     range: "bytes=\(locatorOffset)-\(locatorOffset + 55)",
                                                     limit: 56, timeout: remaining()),
                  record.data.count >= 56,
                  record.data.uint32(at: 0) == 0x06064b50,
                  let size = record.data.uint64(at: 40),
                  let offset = record.data.uint64(at: 48),
                  size <= UInt64(Self.directoryLimit)
            else { return nil }
            directorySize = Int(size)
            directoryOffset = Int(offset)
            totalSize = record.totalSize ?? totalSize
        }

        guard directorySize > 0, directorySize <= Self.directoryLimit,
              directoryOffset >= 0
        else { return nil }
        if let totalSize, directoryOffset + directorySize > totalSize
        {
            return nil
        }

        // 2. Central directory: reuse the tail when it
        //    already covers it.
        let directory: Data
        if let tailStart = tail.rangeStart,
           directoryOffset >= tailStart,
           directoryOffset + directorySize <= tailStart + tail.data.count
        {
            let lower = directoryOffset - tailStart
            directory = tail.data.subdata(in: lower..<(lower + directorySize))
        }
        else
        {
            guard remaining() > 0,
                  let fetched = await Self.fetchRange(url: tail.finalURL,
                                                      range: "bytes=\(directoryOffset)-\(directoryOffset + directorySize - 1)",
                                                      limit: directorySize, timeout: remaining()),
                  fetched.data.count == directorySize
            else { return nil }
            directory = fetched.data
        }

        guard let entry = Self.findInfoPlistEntry(in: directory),
              entry.compressedSize <= Self.plistLimit,
              entry.uncompressedSize <= Self.plistLimit,
              entry.compressedSize > 0 || entry.uncompressedSize == 0
        else { return nil }

        // Whole package already in hand (small file,
        // or a server that ignored Range but fit the
        // cap): read the entry straight from the tail.
        if tail.rangeStart == 0, tail.totalSize == tail.data.count,
           entry.localOffset + 30 <= tail.data.count,
           tail.data.uint32(at: entry.localOffset) == 0x04034b50,
           let nameLength = tail.data.uint16(at: entry.localOffset + 26),
           let extraLength = tail.data.uint16(at: entry.localOffset + 28)
        {
            let dataOffset = entry.localOffset + 30 + Int(nameLength) + Int(extraLength)
            guard dataOffset + entry.compressedSize <= tail.data.count,
                  let plistData = Self.inflate(tail.data.subdata(in: dataOffset..<(dataOffset + entry.compressedSize)),
                                               method: entry.method,
                                               expectedSize: entry.uncompressedSize),
                  let parser = try? InfoPlistParser(data: plistData),
                  let bundleID = parser.bundleIdentifier,
                  Self.isPlausibleBundleID(bundleID)
            else { return nil }
            return Identity(bundleID: bundleID,
                            name: parser.displayName ?? parser.bundleName,
                            version: parser.shortVersionString ?? parser.displayVersion)
        }

        // 3. Local header (its name/extra lengths may
        //    differ from the directory's), then the
        //    entry data itself.
        guard remaining() > 0,
              let header = await Self.fetchRange(url: tail.finalURL,
                                                 range: "bytes=\(entry.localOffset)-\(entry.localOffset + 29)",
                                                 limit: 30, timeout: remaining()),
              header.data.count == 30,
              header.data.uint32(at: 0) == 0x04034b50,
              let nameLength = header.data.uint16(at: 26),
              let extraLength = header.data.uint16(at: 28)
        else { return nil }

        let dataOffset = entry.localOffset + 30 + Int(nameLength) + Int(extraLength)
        if let totalSize, dataOffset + entry.compressedSize > totalSize
        {
            return nil
        }
        guard remaining() > 0,
              let payload = await Self.fetchRange(url: tail.finalURL,
                                                  range: "bytes=\(dataOffset)-\(dataOffset + entry.compressedSize - 1)",
                                                  limit: entry.compressedSize, timeout: remaining()),
              payload.data.count == entry.compressedSize,
              let plistData = Self.inflate(payload.data, method: entry.method,
                                           expectedSize: entry.uncompressedSize),
              let parser = try? InfoPlistParser(data: plistData),
              let bundleID = parser.bundleIdentifier,
              Self.isPlausibleBundleID(bundleID)
        else { return nil }

        return Identity(bundleID: bundleID,
                        name: parser.displayName ?? parser.bundleName,
                        version: parser.shortVersionString ?? parser.displayVersion)
    }

    private static func isPlausibleBundleID(_ bundleID: String) -> Bool
    {
        guard !bundleID.isEmpty, bundleID.count <= 255 else { return false }
        return bundleID.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
    }

    // MARK: - Range fetching

    private struct FetchedRange
    {
        var data: Data
        var finalURL: URL
        var rangeStart: Int?
        var totalSize: Int?
    }

    /// One Range GET, hard-capped at `limit` bytes
    /// received: a server ignoring Range and sending
    /// the whole package is cut off at the cap and
    /// the peek abandoned, never buffered whole.
    /// Redirects (GitHub → signed S3 URL) are followed
    /// by URLSession; later requests go straight to
    /// the final URL.
    private static func fetchRange(url: URL, range: String, limit: Int, timeout: TimeInterval) async -> FetchedRange?
    {
        var request = URLRequest(url: url)
        request.setValue(range, forHTTPHeaderField: "Range")
        request.timeoutInterval = max(timeout, 0.1)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = max(timeout, 0.1)
        configuration.timeoutIntervalForResource = max(timeout, 0.1)

        let collector = RangeCollector(limit: limit)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.dataTask(with: request)
        let result: (Data, URLResponse)? = await withCheckedContinuation { continuation in
            collector.completion = { continuation.resume(returning: $0) }
            task.resume()
        }
        guard let (data, response) = result,
              let http = response as? HTTPURLResponse,
              let finalURL = http.url
        else { return nil }

        if http.statusCode == 200
        {
            // Range ignored: only usable when the whole
            // body fit under the cap (small package).
            guard data.count <= limit else { return nil }
            return FetchedRange(data: data, finalURL: finalURL,
                                rangeStart: 0, totalSize: data.count)
        }
        guard http.statusCode == 206,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = Self.parseContentRange(contentRange),
              parsed.end - parsed.start + 1 == data.count
        else { return nil }
        return FetchedRange(data: data, finalURL: finalURL,
                            rangeStart: parsed.start, totalSize: parsed.total)
    }

    /// "bytes 123-456/789" (total may be "*").
    private static func parseContentRange(_ value: String) -> (start: Int, end: Int, total: Int?)?
    {
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes" else { return nil }
        let halves = parts[1].split(separator: "/")
        guard halves.count == 2 else { return nil }
        let bounds = halves[0].split(separator: "-")
        guard bounds.count == 2,
              let start = Int(bounds[0]), let end = Int(bounds[1]),
              start >= 0, end >= start
        else { return nil }
        let total = halves[1] == "*" ? nil : Int(halves[1])
        if let total, end >= total { return nil }
        return (start, end, total)
    }

    private final class RangeCollector: NSObject, URLSessionDataDelegate
    {
        private let limit: Int
        private var data = Data()
        private var finished = false
        var completion: (((Data, URLResponse)?) -> Void)?

        init(limit: Int)
        {
            self.limit = limit
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data)
        {
            self.data.append(data)
            if self.data.count > self.limit
            {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)
        {
            guard !self.finished else { return }
            self.finished = true
            if error != nil || self.data.count > self.limit
            {
                self.completion?(nil)
            }
            else if let response = task.response
            {
                self.completion?((self.data, response))
            }
            else
            {
                self.completion?(nil)
            }
        }
    }

    // MARK: - Zip parsing (all bounds-checked)

    private struct EndOfCentralDirectory
    {
        var directoryOffset: Int
        var directorySize: Int
        var isZip64: Bool
        var zip64LocatorOffset: Int?
    }

    private static func findEndOfCentralDirectory(in data: Data) -> EndOfCentralDirectory?
    {
        // EOCD is 22 bytes + optional comment; scan
        // backwards for its signature with a comment
        // length that lands exactly on the data end.
        guard data.count >= 22 else { return nil }
        var index = data.count - 22
        while index >= 0
        {
            if data.uint32(at: index) == 0x06054b50,
               let commentLength = data.uint16(at: index + 20),
               index + 22 + Int(commentLength) == data.count,
               let entries = data.uint16(at: index + 10),
               let size = data.uint32(at: index + 12),
               let offset = data.uint32(at: index + 16)
            {
                let isZip64 = entries == 0xFFFF || size == 0xFFFFFFFF || offset == 0xFFFFFFFF
                var locatorOffset: Int?
                if isZip64
                {
                    // Locator (20 bytes) sits right
                    // before EOCD; its record offset is
                    // absolute in the file, but we only
                    // have the tail — the caller fetches
                    // by absolute offset, so recover it
                    // from the locator when present in
                    // the tail. Without the tail's start
                    // we cannot know the locator's own
                    // absolute position, so read the
                    // zip64 record offset it carries.
                    guard index >= 20,
                          data.uint32(at: index - 20) == 0x07064b50,
                          let recordOffset = data.uint64(at: index - 20 + 8),
                          recordOffset <= UInt64(Int.max)
                    else { return nil }
                    locatorOffset = Int(recordOffset)
                }
                return EndOfCentralDirectory(directoryOffset: Int(offset),
                                             directorySize: Int(size),
                                             isZip64: isZip64,
                                             zip64LocatorOffset: locatorOffset)
            }
            index -= 1
        }
        return nil
    }

    private struct DirectoryEntry
    {
        var method: Int
        var compressedSize: Int
        var uncompressedSize: Int
        var localOffset: Int
    }

    private static func findInfoPlistEntry(in directory: Data) -> DirectoryEntry?
    {
        var index = 0
        while index + 46 <= directory.count
        {
            guard directory.uint32(at: index) == 0x02014b50,
                  let method = directory.uint16(at: index + 10),
                  let compressed = directory.uint32(at: index + 20),
                  let uncompressed = directory.uint32(at: index + 24),
                  let nameLength = directory.uint16(at: index + 28),
                  let extraLength = directory.uint16(at: index + 30),
                  let commentLength = directory.uint16(at: index + 32),
                  let localOffset = directory.uint32(at: index + 42)
            else { return nil }

            let nameStart = index + 46
            let nameEnd = nameStart + Int(nameLength)
            let entryEnd = nameEnd + Int(extraLength) + Int(commentLength)
            guard entryEnd <= directory.count else { return nil }

            let name = String(decoding: directory[nameStart..<nameEnd], as: UTF8.self)
            let components = name.components(separatedBy: "/")
            if components.count == 3, components[0] == "Payload",
               components[1].hasSuffix(".app"), components[2] == "Info.plist"
            {
                var compressedSize = Int(compressed)
                var uncompressedSize = Int(uncompressed)
                var offset = Int(localOffset)
                // Zip64 extra field carries the real
                // values for any field saturated at
                // 0xFFFFFFFF, in uncompressed,
                // compressed, offset order.
                if compressed == 0xFFFFFFFF || uncompressed == 0xFFFFFFFF || localOffset == 0xFFFFFFFF
                {
                    guard let values = Self.zip64Values(in: directory[nameEnd..<(nameEnd + Int(extraLength))])
                    else { return nil }
                    var cursor = 0
                    if uncompressed == 0xFFFFFFFF
                    {
                        guard cursor < values.count, values[cursor] <= UInt64(Self.plistLimit) else { return nil }
                        uncompressedSize = Int(values[cursor]); cursor += 1
                    }
                    if compressed == 0xFFFFFFFF
                    {
                        guard cursor < values.count, values[cursor] <= UInt64(Self.plistLimit) else { return nil }
                        compressedSize = Int(values[cursor]); cursor += 1
                    }
                    if localOffset == 0xFFFFFFFF
                    {
                        guard cursor < values.count, values[cursor] <= UInt64(Int.max) else { return nil }
                        offset = Int(values[cursor])
                    }
                }
                return DirectoryEntry(method: Int(method),
                                      compressedSize: compressedSize,
                                      uncompressedSize: uncompressedSize,
                                      localOffset: offset)
            }
            index = entryEnd
        }
        return nil
    }

    private static func zip64Values(in extra: Data.SubSequence) -> [UInt64]?
    {
        var values = [UInt64]()
        var index = extra.startIndex
        while index + 4 <= extra.endIndex
        {
            let data = Data(extra)
            let base = index - extra.startIndex
            guard let tag = data.uint16(at: base),
                  let size = data.uint16(at: base + 2),
                  base + 4 + Int(size) <= data.count
            else { return nil }
            if tag == 0x0001
            {
                var cursor = base + 4
                while cursor + 8 <= base + 4 + Int(size)
                {
                    guard let value = data.uint64(at: cursor) else { return nil }
                    values.append(value)
                    cursor += 8
                }
                return values
            }
            index += 4 + Int(size)
        }
        return nil
    }

    private static func inflate(_ data: Data, method: Int, expectedSize: Int) -> Data?
    {
        switch method
        {
        case 0:
            return data.count == expectedSize ? data : nil
        case 8:
            guard expectedSize > 0, expectedSize <= Self.plistLimit else { return nil }
            var output = Data(count: expectedSize)
            let written = output.withUnsafeMutableBytes { destination in
                data.withUnsafeBytes { source in
                    compression_decode_buffer(destination.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                              expectedSize,
                                              source.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                              data.count,
                                              nil, COMPRESSION_ZLIB)
                }
            }
            return written == expectedSize ? output : nil
        default:
            return nil
        }
    }
}

private extension Data
{
    func uint16(at offset: Int) -> UInt16?
    {
        guard offset >= 0, offset + 2 <= self.count else { return nil }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func uint32(at offset: Int) -> UInt32?
    {
        guard offset >= 0, offset + 4 <= self.count else { return nil }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }

    func uint64(at offset: Int) -> UInt64?
    {
        guard offset >= 0, offset + 8 <= self.count else { return nil }
        var value: UInt64 = 0
        for i in 0..<8
        {
            value |= UInt64(self[offset + i]) << (8 * i)
        }
        return value
    }
}

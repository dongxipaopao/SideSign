//
//  Archive.swift
//  SideSign
//
//  Created by Magesh K on 28/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import libdeflate
#if canImport(Compression)
import Compression
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#elseif canImport(Bionic)
import Bionic
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum Archive {

    public struct Entry: Sendable, Hashable {
        public let filename: String
        public let uncompressedSize: Int64
        public let compressedSize: Int64
        public let crc: UInt32
        public let externalAttributes: UInt32
        public let compressionMethod: UInt16
        public let localHeaderOffset: UInt64

        public var isDirectory: Bool {
            return filename.hasSuffix("/") || ((externalAttributes >> 16) & 0o040000 != 0)
        }

        public var isSymlink: Bool {
            return ((externalAttributes >> 16) & 0o170000) == 0o120000
        }

        public var posixPermissions: UInt32 {
            let perms = (externalAttributes >> 16) & 0o777
            if perms != 0 { return perms }
            return isDirectory ? 0o755 : 0o644
        }

        public init(
            filename: String,
            uncompressedSize: Int64,
            compressedSize: Int64,
            crc: UInt32,
            externalAttributes: UInt32,
            compressionMethod: UInt16 = 0,
            localHeaderOffset: UInt64 = 0
        ) {
            self.filename = filename
            self.uncompressedSize = uncompressedSize
            self.compressedSize = compressedSize
            self.crc = crc
            self.externalAttributes = externalAttributes
            self.compressionMethod = compressionMethod
            self.localHeaderOffset = localHeaderOffset
        }
    }

    public final class Reader {
        private let fileURL: URL
        private let fileHandle: FileHandle
        private let parsedEntries: [Entry]
        private var currentIndex: Int = 0

        private init(fileURL: URL, fileHandle: FileHandle, entries: [Entry]) {
            self.fileURL = fileURL
            self.fileHandle = fileHandle
            self.parsedEntries = entries
            self.currentIndex = 0
        }

        deinit {
            try? fileHandle.close()
        }

        public static func open(at url: URL) throws -> Reader {
            verboseLog("[SideSign] Archive.Reader.open(at: \(url.path)) started")
            guard FileManager.default.fileExists(atPath: url.path) else {
                debugLog("[SideSign] Archive.Reader.open failed: file not found at \(url.path)")
                throw Archive.Error.fileNotFound(url)
            }

            guard let handle = try? FileHandle(forReadingFrom: url) else {
                throw Archive.Error.readFailed(url)
            }

            let entries = try parseCentralDirectory(handle: handle, fileURL: url)
            verboseLog("[SideSign] Archive.Reader.open succeeded with \(entries.count) entries")
            return Reader(fileURL: url, fileHandle: handle, entries: entries)
        }

        public func goToFirstFile() throws {
            verboseLog("[SideSign] Archive.Reader.goToFirstFile called")
            guard !parsedEntries.isEmpty else {
                throw Archive.Error.readFailed(fileURL)
            }
            currentIndex = 0
        }

        public func goToNextFile() -> Bool {
            let nextIndex = currentIndex + 1
            let hasNext = nextIndex < parsedEntries.count
            if hasNext {
                currentIndex = nextIndex
            }
            verboseLog("[SideSign] Archive.Reader.goToNextFile called. Has next file: \(hasNext)")
            return hasNext
        }

        public func currentFilename() throws -> String {
            guard currentIndex < parsedEntries.count else {
                throw Archive.Error.readFailed(fileURL)
            }
            let filename = parsedEntries[currentIndex].filename
            verboseLog("[SideSign] Archive.Reader.currentFilename retrieved: \(filename)")
            return filename
        }

        public func currentFileExternalAttributes() -> UInt32 {
            guard currentIndex < parsedEntries.count else { return 0 }
            return parsedEntries[currentIndex].externalAttributes
        }

        public func currentEntry() throws -> Entry {
            guard currentIndex < parsedEntries.count else {
                throw Archive.Error.readFailed(fileURL)
            }
            return parsedEntries[currentIndex]
        }

        public func entries() throws -> [Entry] {
            return parsedEntries
        }

        public func readCurrentFile() throws -> Data {
            guard currentIndex < parsedEntries.count else {
                throw Archive.Error.readFailed(fileURL)
            }
            let entry = parsedEntries[currentIndex]
            verboseLog("[SideSign] Archive.Reader.readCurrentFile started for \(entry.filename)")
            return try extractData(for: entry)
        }

        public func extractCurrentFile(to destinationURL: URL) throws {
            guard currentIndex < parsedEntries.count else {
                throw Archive.Error.readFailed(fileURL)
            }
            let entry = parsedEntries[currentIndex]
            verboseLog("[SideSign] Archive.Reader.extractCurrentFile started: \(entry.filename) -> \(destinationURL.path)")

            let fileManager = FileManager.default
            if entry.isDirectory {
                try fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                applyPermissions(entry.posixPermissions, to: destinationURL)
                verboseLog("[SideSign] Archive.Reader.extractCurrentFile created directory")
                return
            }

            let parentDir = destinationURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // Stream to disk in chunks. Loading a multi-GB entry (e.g. a
            // game's RomFS.img) into Data first gets the app jetsam-killed
            // on iPhone long before extraction finishes.
            try extractStreaming(entry, to: destinationURL)
            applyPermissions(entry.posixPermissions | 0o600, to: destinationURL)
            verboseLog("[SideSign] Archive.Reader.extractCurrentFile completed successfully")
        }

        private func entryDataOffset(_ entry: Entry) throws -> UInt64 {
            try fileHandle.seek(toOffset: entry.localHeaderOffset)
            guard let localHeaderData = try fileHandle.read(upToCount: 30), localHeaderData.count == 30 else {
                throw Archive.Error.readFailed(fileURL)
            }
            guard localHeaderData.readUInt32LE(at: 0) == 0x04034b50 else {
                throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): no local header at offset \(entry.localHeaderOffset)")
            }
            let nameLen = Int(localHeaderData.readUInt16LE(at: 26))
            let extraLen = Int(localHeaderData.readUInt16LE(at: 28))
            return entry.localHeaderOffset + 30 + UInt64(nameLen + extraLen)
        }

        private func extractStreaming(_ entry: Entry, to destinationURL: URL) throws {
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            guard fileManager.createFile(atPath: destinationURL.path, contents: nil) else {
                throw Archive.Error.writeFailed(destinationURL)
            }
            let output = try FileHandle(forWritingTo: destinationURL)
            defer { try? output.close() }

            try fileHandle.seek(toOffset: try entryDataOffset(entry))
            var remaining = entry.compressedSize
            var written: Int64 = 0
            var crc: UInt32 = 0
            let chunkSize = 1_048_576

            func emit(_ data: Data) throws {
                if data.isEmpty { return }
                crc = data.withUnsafeBytes { libdeflate_crc32(crc, $0.baseAddress, $0.count) }
                try output.write(contentsOf: data)
                written += Int64(data.count)
                if written > entry.uncompressedSize {
                    throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): produced more than the \(entry.uncompressedSize) bytes the central directory declares")
                }
            }

            // Whole-entry libdeflate retry for a deflate entry the streaming
            // decoder rejected. It only succeeds when the decompressed bytes
            // match the declared size and CRC exactly, so a genuinely
            // damaged entry still fails here; a streaming-decoder
            // misjudgment on intact data installs instead of erroring.
            var triedFallback = false
            func libdeflateFallback() throws {
                triedFallback = true
                let data = try extractData(for: entry)
                try output.seek(toOffset: 0)
                try output.truncate(atOffset: 0)
                if !data.isEmpty {
                    try output.write(contentsOf: data)
                }
                written = Int64(data.count)
                crc = data.withUnsafeBytes { libdeflate_crc32(0, $0.baseAddress, $0.count) }
                remaining = 0
            }

            if entry.compressionMethod == 0 {
                while remaining > 0 {
                    // autoreleasepool per chunk: FileHandle.read returns
                    // Data backed by autoreleased NSData, and this whole
                    // extraction is one synchronous call, so without a
                    // pool drain per chunk every chunk read stays resident
                    // and a multi-GB entry jetsam-kills the app despite
                    // the nominal 1 MB streaming.
                    try autoreleasepool {
                        let want = Int(min(Int64(chunkSize), remaining))
                        guard let data = try fileHandle.read(upToCount: want), !data.isEmpty else {
                            throw Archive.Error.readFailed(fileURL)
                        }
                        remaining -= Int64(data.count)
                        try emit(data)
                    }
                }
            } else if entry.compressionMethod == 8 {
                if entry.uncompressedSize == 0 {
                    // Empty file: packers emit a 0-byte payload or a 2-byte
                    // empty deflate block; neither needs the decoder, and
                    // finalizing an empty stream reads as an error.
                    remaining = 0
                } else {
                #if canImport(Compression)
                do {
                    var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
                    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                        throw Archive.Error.readFailed(fileURL)
                    }
                    defer { compression_stream_destroy(&stream) }
                    var dstBuffer = [UInt8](repeating: 0, count: chunkSize)
                    // Input the decoder has not consumed yet. It may stop
                    // mid-chunk when it needs more input to finish a symbol
                    // or block, or when the output buffer filled; the tail
                    // is carried over, never treated as corruption.
                    var pending: [UInt8] = []
                    var status = COMPRESSION_STATUS_OK
                    while status == COMPRESSION_STATUS_OK {
                        if pending.isEmpty && remaining > 0 {
                            let want = Int(min(Int64(chunkSize), remaining))
                            pending = try autoreleasepool {
                                guard let data = try fileHandle.read(upToCount: want), !data.isEmpty else {
                                    throw Archive.Error.readFailed(fileURL)
                                }
                                remaining -= Int64(data.count)
                                return [UInt8](data)
                            }
                        }
                        let srcCount = pending.count
                        var produced = 0
                        var consumed = 0
                        try pending.withUnsafeBufferPointer { srcPtr in
                            try dstBuffer.withUnsafeMutableBufferPointer { dstPtr in
                                stream.src_ptr = srcPtr.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                                stream.src_size = srcCount
                                stream.dst_ptr = dstPtr.baseAddress ?? UnsafeMutablePointer<UInt8>(bitPattern: 1)!
                                stream.dst_size = dstPtr.count
                                // FINALIZE only on a call with no input
                                // left to feed, per Apple's stream sample:
                                // setting it while src still holds the
                                // entry's last chunk (every entry whose
                                // compressed size fits one chunk) makes
                                // the decoder reject otherwise intact
                                // deflate data.
                                let flags: Int32 = (srcCount == 0 && remaining == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                                status = compression_stream_process(&stream, flags)
                                produced = dstPtr.count - stream.dst_size
                                consumed = srcCount - stream.src_size
                                if produced > 0 {
                                    try emit(Data(bytes: dstPtr.baseAddress!, count: produced))
                                }
                            }
                        }
                        if consumed > 0 {
                            pending.removeFirst(consumed)
                        }
                        if status == COMPRESSION_STATUS_ERROR {
                            throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): deflate decoder error")
                        }
                        if status == COMPRESSION_STATUS_END {
                            break
                        }
                        if produced == 0 && consumed == 0 {
                            if remaining > 0 {
                                // No progress on this input alone: the
                                // decoder needs the next chunk appended to
                                // the unconsumed tail before it can proceed.
                                let want = Int(min(Int64(chunkSize), remaining))
                                pending += try autoreleasepool {
                                    guard let data = try fileHandle.read(upToCount: want), !data.isEmpty else {
                                        throw Archive.Error.readFailed(fileURL)
                                    }
                                    remaining -= Int64(data.count)
                                    return [UInt8](data)
                                }
                                continue
                            }
                            // No input left, no output produced, input not
                            // consumed: the stream is genuinely stuck. (The
                            // old loop also threw here after a single
                            // finalize call even when output was still
                            // draining, and whenever a chunk boundary left
                            // input unconsumed with no output yet.)
                            throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): deflate stream stalled with \(pending.count) unconsumed bytes")
                        }
                    }
                    guard status == COMPRESSION_STATUS_END else {
                        throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): deflate stream did not terminate")
                    }
                } catch let error as Archive.Error {
                    switch error {
                    case .corruptEntry, .corruptArchive:
                        // iBuilder-style exports deflate only entries up to
                        // 16 MiB; the cap keeps a fallback retry from
                        // loading a multi-GB entry into memory.
                        guard entry.uncompressedSize <= 134_217_728 else { throw error }
                        try libdeflateFallback()
                    default:
                        throw error
                    }
                }
                #else
                let data = try extractData(for: entry)
                try emit(data)
                remaining = 0
                #endif
                }
            } else {
                throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): unsupported compression method \(entry.compressionMethod)")
            }

            if entry.compressionMethod == 8 && !triedFallback
                && entry.uncompressedSize > 0 && entry.uncompressedSize <= 134_217_728
                && (written != entry.uncompressedSize || (entry.crc != 0 && crc != entry.crc)) {
                // Streaming decoder ended but disagrees with the directory:
                // let libdeflate arbitrate before calling it corrupt.
                try libdeflateFallback()
            }
            try output.synchronize()
            guard written == entry.uncompressedSize else {
                throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): extracted \(written) of \(entry.uncompressedSize) bytes")
            }
            if entry.crc != 0 && crc != entry.crc {
                throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): CRC mismatch (expected \(String(entry.crc, radix: 16)), got \(String(crc, radix: 16)))")
            }
        }

        private func extractData(for entry: Entry) throws -> Data {
            if entry.isDirectory || entry.uncompressedSize == 0 {
                return Data()
            }

            try fileHandle.seek(toOffset: entry.localHeaderOffset)
            guard let localHeaderData = try fileHandle.read(upToCount: 30), localHeaderData.count == 30 else {
                throw Archive.Error.readFailed(fileURL)
            }

            let magic = localHeaderData.readUInt32LE(at: 0)
            guard magic == 0x04034b50 else {
                throw Archive.Error.corruptArchive(fileURL)
            }

            let nameLen = Int(localHeaderData.readUInt16LE(at: 26))
            let extraLen = Int(localHeaderData.readUInt16LE(at: 28))
            let skipOffset = entry.localHeaderOffset + 30 + UInt64(nameLen + extraLen)

            try fileHandle.seek(toOffset: skipOffset)
            guard let rawData = try fileHandle.read(upToCount: Int(entry.compressedSize)),
                  rawData.count == Int(entry.compressedSize) else {
                throw Archive.Error.readFailed(fileURL)
            }

            if entry.compressionMethod == 0 {
                if entry.crc != 0 {
                    let computedCRC = rawData.withUnsafeBytes { rawBuf in
                        libdeflate_crc32(0, rawBuf.baseAddress, rawBuf.count)
                    }
                    guard computedCRC == entry.crc else {
                        throw Archive.Error.corruptArchive(fileURL)
                    }
                }
                return rawData
            } else if entry.compressionMethod == 8 {
                guard let decompressor = libdeflate_alloc_decompressor() else {
                    throw Archive.Error.readFailed(fileURL)
                }
                defer { libdeflate_free_decompressor(decompressor) }

                var uncompressed = Data(count: Int(entry.uncompressedSize))
                var actualOutBytes: Int = 0

                let result = uncompressed.withUnsafeMutableBytes { outBuf in
                    rawData.withUnsafeBytes { inBuf in
                        libdeflate_deflate_decompress(
                            decompressor,
                            inBuf.baseAddress,
                            inBuf.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &actualOutBytes
                        )
                    }
                }

                guard result == LIBDEFLATE_SUCCESS, actualOutBytes == Int(entry.uncompressedSize) else {
                    debugLog("[SideSign] Archive.Reader decompress failed with libdeflate result: \(result.rawValue)")
                    throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): libdeflate failed (result \(result.rawValue))")
                }

                if entry.crc != 0 {
                    let computedCRC = uncompressed.withUnsafeBytes { outBuf in
                        libdeflate_crc32(0, outBuf.baseAddress, outBuf.count)
                    }
                    guard computedCRC == entry.crc else {
                        debugLog("[SideSign] Archive.Reader CRC mismatch for \(entry.filename): expected \(entry.crc), got \(computedCRC)")
                        throw Archive.Error.corruptEntry(fileURL, "\(entry.filename): CRC mismatch (expected \(String(entry.crc, radix: 16)), got \(String(computedCRC, radix: 16)))")
                    }
                }
                return uncompressed
            } else {
                throw Archive.Error.corruptArchive(fileURL)
            }
        }

        private static func parseCentralDirectory(handle: FileHandle, fileURL: URL) throws -> [Entry] {
            let fileSize = try handle.seekToEnd()
            guard fileSize >= 22 else {
                throw Archive.Error.corruptArchive(fileURL)
            }

            let searchLen = min(fileSize, 65536 + 22)
            let searchOffset = fileSize - searchLen
            try handle.seek(toOffset: searchOffset)
            guard let searchData = try handle.read(upToCount: Int(searchLen)), !searchData.isEmpty else {
                throw Archive.Error.readFailed(fileURL)
            }

            var eocdOffsetInSearch: Int? = nil
            // Prefer the signature whose declared comment length accounts
            // for exactly the trailing bytes, so an EOCD signature embedded
            // in a zip comment is not mistaken for the record itself. Fall
            // back to the last signature for archives with trailing junk.
            for i in stride(from: searchData.count - 22, through: 0, by: -1) {
                if searchData.readUInt32LE(at: i) == 0x06054b50,
                   i + 22 + Int(searchData.readUInt16LE(at: i + 20)) == searchData.count {
                    eocdOffsetInSearch = i
                    break
                }
            }
            if eocdOffsetInSearch == nil {
                for i in stride(from: searchData.count - 22, through: 0, by: -1) {
                    if searchData.readUInt32LE(at: i) == 0x06054b50 {
                        eocdOffsetInSearch = i
                        break
                    }
                }
            }

            guard let eocdPos = eocdOffsetInSearch else {
                throw Archive.Error.corruptArchive(fileURL)
            }

            var totalEntries = UInt64(searchData.readUInt16LE(at: eocdPos + 10))
            var cdSize = UInt64(searchData.readUInt32LE(at: eocdPos + 12))
            var cdOffset = UInt64(searchData.readUInt32LE(at: eocdPos + 16))

            // ZIP64: saturated EOCD fields mean the real values live in the
            // ZIP64 end-of-central-directory record, located via the locator
            // immediately before the classic EOCD. Packers emit this once an
            // archive passes ~2-4 GB, exactly the large-game case.
            if totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
                let eocdAbsolute = searchOffset + UInt64(eocdPos)
                guard eocdAbsolute >= 20 else { throw Archive.Error.corruptArchive(fileURL) }
                try handle.seek(toOffset: eocdAbsolute - 20)
                guard let locator = try handle.read(upToCount: 20), locator.count == 20,
                      locator.readUInt32LE(at: 0) == 0x07064b50 else {
                    throw Archive.Error.corruptArchive(fileURL)
                }
                let zip64Offset = locator.readUInt64LE(at: 8)
                try handle.seek(toOffset: zip64Offset)
                guard let record = try handle.read(upToCount: 56), record.count == 56,
                      record.readUInt32LE(at: 0) == 0x06064b50 else {
                    throw Archive.Error.corruptArchive(fileURL)
                }
                totalEntries = record.readUInt64LE(at: 32)
                cdSize = record.readUInt64LE(at: 40)
                cdOffset = record.readUInt64LE(at: 48)
            }

            guard totalEntries <= 10_000_000, cdOffset + cdSize <= fileSize, cdSize <= 268_435_456 else {
                throw Archive.Error.corruptArchive(fileURL)
            }

            try handle.seek(toOffset: cdOffset)
            guard let cdData = try handle.read(upToCount: Int(cdSize)), cdData.count == Int(cdSize) else {
                throw Archive.Error.readFailed(fileURL)
            }

            var entries: [Entry] = []
            var offset = 0
            for entryIndex in 0..<totalEntries {
                guard offset + 46 <= cdData.count else {
                    throw Archive.Error.corruptEntry(fileURL, "central directory truncated at entry \(entryIndex) of \(totalEntries)")
                }
                let magic = cdData.readUInt32LE(at: offset)
                guard magic == 0x02014b50 else {
                    throw Archive.Error.corruptEntry(fileURL, "central directory entry \(entryIndex) of \(totalEntries) has a bad signature")
                }

                let method = cdData.readUInt16LE(at: offset + 10)
                let crc = cdData.readUInt32LE(at: offset + 16)
                var compSize = Int64(cdData.readUInt32LE(at: offset + 20))
                var uncompSize = Int64(cdData.readUInt32LE(at: offset + 24))
                let nameLen = Int(cdData.readUInt16LE(at: offset + 28))
                let extraLen = Int(cdData.readUInt16LE(at: offset + 30))
                let commentLen = Int(cdData.readUInt16LE(at: offset + 32))
                let externalAttr = cdData.readUInt32LE(at: offset + 38)
                var localOffset = UInt64(cdData.readUInt32LE(at: offset + 42))

                let nameStart = offset + 46
                guard nameStart + nameLen + extraLen + commentLen <= cdData.count else {
                    throw Archive.Error.corruptEntry(fileURL, "central directory entry \(entryIndex) of \(totalEntries) overruns the directory")
                }

                // ZIP64 extra field (0x0001): 64-bit values, in order, for
                // each classic field that is saturated.
                var extraPos = nameStart + nameLen
                let extraEnd = extraPos + extraLen
                while extraPos + 4 <= extraEnd {
                    let tag = cdData.readUInt16LE(at: extraPos)
                    let size = Int(cdData.readUInt16LE(at: extraPos + 2))
                    let valuePos = extraPos + 4
                    guard valuePos + size <= extraEnd else { break }
                    if tag == 0x0001 {
                        var p = valuePos
                        if uncompSize == 0xFFFF_FFFF, p + 8 <= valuePos + size {
                            uncompSize = Int64(cdData.readUInt64LE(at: p)); p += 8
                        }
                        if compSize == 0xFFFF_FFFF, p + 8 <= valuePos + size {
                            compSize = Int64(cdData.readUInt64LE(at: p)); p += 8
                        }
                        if localOffset == 0xFFFF_FFFF, p + 8 <= valuePos + size {
                            localOffset = cdData.readUInt64LE(at: p); p += 8
                        }
                    }
                    extraPos = valuePos + size
                }
                let nameBytes = cdData.subdata(in: nameStart..<(nameStart + nameLen))
                let filename = String(data: nameBytes, encoding: .utf8) ?? String(decoding: nameBytes, as: UTF8.self)

                entries.append(Entry(
                    filename: filename,
                    uncompressedSize: uncompSize,
                    compressedSize: compSize,
                    crc: crc,
                    externalAttributes: externalAttr,
                    compressionMethod: method,
                    localHeaderOffset: localOffset
                ))

                offset = nameStart + nameLen + extraLen + commentLen
            }

            return entries
        }

        private func applyPermissions(_ permissions: UInt32, to url: URL) {
            #if !os(Windows)
            #if canImport(Darwin) || canImport(Android) || canImport(Bionic) || canImport(Glibc) || canImport(Musl)
            _ = chmod(url.path, mode_t(permissions))
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: permissions)], ofItemAtPath: url.path)
            #endif
        }
    }

    public final class Writer {
        private let destinationURL: URL
        private let fileHandle: FileHandle
        private var compressLevel: Int16 = 0
        private var currentOffset: UInt64 = 0
        private var centralDirectoryEntries: [CentralDirectoryRecord] = []
        private var isClosed: Bool = false

        private struct CentralDirectoryRecord {
            let filename: String
            let compressionMethod: UInt16
            let modTime: UInt16
            let modDate: UInt16
            let crc32: UInt32
            let compressedSize: UInt64
            let uncompressedSize: UInt64
            let externalAttributes: UInt32
            let localHeaderOffset: UInt64
        }

        private init(destinationURL: URL, fileHandle: FileHandle) {
            self.destinationURL = destinationURL
            self.fileHandle = fileHandle
            self.currentOffset = 0
            self.compressLevel = 0
        }

        deinit {
            if !isClosed {
                try? close()
            }
        }

        public static func create(at url: URL) throws -> Writer {
            verboseLog("[SideSign] Archive.Writer.create(at: \(url.path)) started")
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
            guard fileManager.createFile(atPath: url.path, contents: nil) else {
                throw Archive.Error.writeFailed(url)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else {
                throw Archive.Error.writeFailed(url)
            }
            verboseLog("[SideSign] Archive.Writer.create succeeded")
            return Writer(destinationURL: url, fileHandle: handle)
        }

        public func setCompressLevel(_ level: Int16) {
            self.compressLevel = level
        }

        public func addFile(at fileURL: URL, pathInZip: String) throws {
            verboseLog("[SideSign] Archive.Writer.addFile started: \(fileURL.path) -> \(pathInZip)")
            let attributes = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)) ?? [:]
            let posixPerms = (attributes[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644
            let modDate = (attributes[.modificationDate] as? Date) ?? Date()
            let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0

            // Stream the file: a multi-GB entry must never be loaded whole
            // (Data(contentsOf:) plus a compressed copy jetsam-kills the
            // app on iPhone). Deflate goes to a temp file first so the
            // local header can carry exact sizes without data descriptors.
            var crc: UInt32 = 0
            var payloadURL = fileURL
            var payloadSize = fileSize
            var method: UInt16 = 0
            var tempURL: URL? = nil
            defer { if let tempURL { try? FileManager.default.removeItem(at: tempURL) } }

            #if canImport(Compression)
            // Entries over 64 MB (game RomFS images) are stored, not
            // deflated: they barely compress, and deflating one writes a
            // second multi-GB temp file and burns minutes of CPU before
            // the upload even starts. Stored entries stream straight
            // from the source file.
            if compressLevel > 0 && fileSize > 0 && fileSize <= 67_108_864 {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sidesign-zip-\(UUID().uuidString).tmp")
                if FileManager.default.createFile(atPath: tmp.path, contents: nil),
                   let input = try? FileHandle(forReadingFrom: fileURL),
                   let output = try? FileHandle(forWritingTo: tmp) {
                    var compressed: UInt64 = 0
                    var ok = true
                    var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
                    if compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK {
                        var dstBuffer = [UInt8](repeating: 0, count: 1_048_576)
                        var status = COMPRESSION_STATUS_OK
                        while ok && status == COMPRESSION_STATUS_OK {
                            let chunk = autoreleasepool { (try? input.read(upToCount: 1_048_576)) ?? nil }
                            let isLast = chunk == nil || chunk!.isEmpty
                            if let chunk, !chunk.isEmpty {
                                crc = chunk.withUnsafeBytes { libdeflate_crc32(crc, $0.baseAddress, $0.count) }
                            }
                            let srcBuffer = [UInt8](chunk ?? Data())
                            srcBuffer.withUnsafeBufferPointer { srcPtr in
                                stream.src_ptr = srcPtr.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                                stream.src_size = srcBuffer.count
                                while ok && (stream.src_size > 0 || isLast) {
                                    let srcBefore = stream.src_size
                                    var produced = 0
                                    dstBuffer.withUnsafeMutableBufferPointer { dstPtr in
                                        stream.dst_ptr = dstPtr.baseAddress ?? UnsafeMutablePointer<UInt8>(bitPattern: 1)!
                                        stream.dst_size = dstPtr.count
                                        let flags: Int32 = (isLast && stream.src_size == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                                        status = compression_stream_process(&stream, flags)
                                        produced = dstPtr.count - stream.dst_size
                                        if produced > 0 {
                                            do {
                                                try output.write(contentsOf: Data(bytes: dstPtr.baseAddress!, count: produced))
                                                compressed += UInt64(produced)
                                            } catch { ok = false }
                                        }
                                        if status == COMPRESSION_STATUS_ERROR { ok = false }
                                    }
                                    if status == COMPRESSION_STATUS_END { break }
                                    if isLast && stream.src_size == 0 && status == COMPRESSION_STATUS_OK
                                        && produced == 0 && srcBefore == 0 {
                                        // Finalize with no input left produced
                                        // nothing and did not end: genuinely
                                        // stuck, store instead. (Output still
                                        // draining after the input ran out is
                                        // normal and must keep looping.)
                                        ok = false
                                    }
                                }
                            }
                            if isLast { break }
                        }
                        compression_stream_destroy(&stream)
                        try? output.synchronize()
                        if ok && status == COMPRESSION_STATUS_END && compressed < fileSize {
                            method = 8
                            payloadURL = tmp
                            payloadSize = compressed
                            tempURL = tmp
                        }
                    }
                    try? input.close()
                    try? output.close()
                    if tempURL == nil { try? FileManager.default.removeItem(at: tmp) }
                }
            }
            #endif

            if method == 0 {
                // Stored: CRC pass over the file, streamed.
                crc = 0
                let input = try FileHandle(forReadingFrom: fileURL)
                while true {
                    // Per-chunk pool: see extractStreaming. Without it the
                    // autoreleased chunk Data accumulates to file size.
                    let done = try autoreleasepool { () throws -> Bool in
                        guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else {
                            return true
                        }
                        crc = chunk.withUnsafeBytes { libdeflate_crc32(crc, $0.baseAddress, $0.count) }
                        return false
                    }
                    if done { break }
                }
                try? input.close()
            }

            try writeEntryHeader(path: pathInZip, method: method, crc: crc,
                                 compressedSize: payloadSize, uncompressedSize: fileSize,
                                 permissions: posixPerms, isDir: false, date: modDate)
            let payload = try FileHandle(forReadingFrom: payloadURL)
            while true {
                let done = try autoreleasepool { () throws -> Bool in
                    guard let chunk = try payload.read(upToCount: 1_048_576), !chunk.isEmpty else {
                        return true
                    }
                    try fileHandle.write(contentsOf: chunk)
                    currentOffset += UInt64(chunk.count)
                    return false
                }
                if done { break }
            }
            try? payload.close()
            verboseLog("[SideSign] Archive.Writer.addFile completed successfully")
        }

        public func writeFile(path: String, data: Data?, permissions: UInt32) throws {
            verboseLog("[SideSign] Archive.Writer.writeFile started for internal path: '\(path)'")
            let isDir = path.hasSuffix("/") || (data == nil)
            let payload = data ?? Data()
            let crc: UInt32 = (isDir || payload.isEmpty) ? 0 :
                payload.withUnsafeBytes { libdeflate_crc32(0, $0.baseAddress, $0.count) }
            try writeEntryHeader(path: path, method: 0, crc: crc,
                                 compressedSize: UInt64(payload.count),
                                 uncompressedSize: UInt64(payload.count),
                                 permissions: permissions, isDir: isDir, date: Date())
            if !payload.isEmpty {
                try fileHandle.write(contentsOf: payload)
                currentOffset += UInt64(payload.count)
            }
        }

        /// Writes the local header (with a ZIP64 extra field when sizes or
        /// the offset saturate the classic 32-bit fields) and records the
        /// central-directory entry. Caller streams the payload afterwards
        /// and advances `currentOffset` by the payload size.
        private func writeEntryHeader(
            path: String,
            method: UInt16,
            crc: UInt32,
            compressedSize: UInt64,
            uncompressedSize: UInt64,
            permissions: UInt32,
            isDir: Bool,
            date: Date
        ) throws {
            guard !isClosed else { throw Archive.Error.writeFailed(destinationURL) }

            let (dosDate, dosTime) = Self.dosDateTime(from: date)
            let nameData = Data(path.utf8)
            let localHeaderOffset = currentOffset
            let needsZip64 = compressedSize >= 0xFFFF_FFFF
                || uncompressedSize >= 0xFFFF_FFFF
                || localHeaderOffset >= 0xFFFF_FFFF

            var extra = Data()
            if needsZip64 {
                extra = Data(count: 4 + 16)
                extra.writeUInt16LE(0x0001, at: 0)
                extra.writeUInt16LE(16, at: 2)
                extra.writeUInt64LE(uncompressedSize, at: 4)
                extra.writeUInt64LE(compressedSize, at: 12)
            }

            var localHeader = Data(count: 30)
            localHeader.writeUInt32LE(0x04034b50, at: 0)
            localHeader.writeUInt16LE(needsZip64 ? 45 : 20, at: 4)
            localHeader.writeUInt16LE(0x0800, at: 6) // UTF-8
            localHeader.writeUInt16LE(method, at: 8)
            localHeader.writeUInt16LE(dosTime, at: 10)
            localHeader.writeUInt16LE(dosDate, at: 12)
            localHeader.writeUInt32LE(crc, at: 14)
            localHeader.writeUInt32LE(needsZip64 ? 0xFFFF_FFFF : UInt32(compressedSize), at: 18)
            localHeader.writeUInt32LE(needsZip64 ? 0xFFFF_FFFF : UInt32(uncompressedSize), at: 22)
            localHeader.writeUInt16LE(UInt16(nameData.count), at: 26)
            localHeader.writeUInt16LE(UInt16(extra.count), at: 28)

            try fileHandle.write(contentsOf: localHeader)
            try fileHandle.write(contentsOf: nameData)
            if !extra.isEmpty { try fileHandle.write(contentsOf: extra) }
            currentOffset += UInt64(30 + nameData.count + extra.count)

            let externalAttr: UInt32
            if isDir {
                externalAttr = (0o040000 | (permissions & 0o777)) << 16
            } else {
                externalAttr = (0o100000 | (permissions & 0o777)) << 16
            }

            centralDirectoryEntries.append(CentralDirectoryRecord(
                filename: path,
                compressionMethod: method,
                modTime: dosTime,
                modDate: dosDate,
                crc32: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                externalAttributes: externalAttr,
                localHeaderOffset: localHeaderOffset
            ))
        }

        public func close() throws {
            guard !isClosed else { return }
            isClosed = true

            let cdStartOffset = currentOffset
            for record in centralDirectoryEntries {
                let nameData = Data(record.filename.utf8)
                let needsZip64 = record.compressedSize >= 0xFFFF_FFFF
                    || record.uncompressedSize >= 0xFFFF_FFFF
                    || record.localHeaderOffset >= 0xFFFF_FFFF

                var extra = Data()
                if needsZip64 {
                    var values = Data()
                    if record.uncompressedSize >= 0xFFFF_FFFF {
                        var field = Data(count: 8); field.writeUInt64LE(record.uncompressedSize, at: 0); values += field
                    }
                    if record.compressedSize >= 0xFFFF_FFFF {
                        var field = Data(count: 8); field.writeUInt64LE(record.compressedSize, at: 0); values += field
                    }
                    if record.localHeaderOffset >= 0xFFFF_FFFF {
                        var field = Data(count: 8); field.writeUInt64LE(record.localHeaderOffset, at: 0); values += field
                    }
                    extra = Data(count: 4)
                    extra.writeUInt16LE(0x0001, at: 0)
                    extra.writeUInt16LE(UInt16(values.count), at: 2)
                    extra += values
                }

                var cdHeader = Data(count: 46)
                cdHeader.writeUInt32LE(0x02014b50, at: 0)
                cdHeader.writeUInt16LE(0x031e, at: 4) // Version made by: UNIX 3.0
                cdHeader.writeUInt16LE(needsZip64 ? 45 : 20, at: 6)
                cdHeader.writeUInt16LE(0x0800, at: 8) // UTF-8
                cdHeader.writeUInt16LE(record.compressionMethod, at: 10)
                cdHeader.writeUInt16LE(record.modTime, at: 12)
                cdHeader.writeUInt16LE(record.modDate, at: 14)
                cdHeader.writeUInt32LE(record.crc32, at: 16)
                cdHeader.writeUInt32LE(record.compressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(record.compressedSize), at: 20)
                cdHeader.writeUInt32LE(record.uncompressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(record.uncompressedSize), at: 24)
                cdHeader.writeUInt16LE(UInt16(nameData.count), at: 28)
                cdHeader.writeUInt16LE(UInt16(extra.count), at: 30)
                cdHeader.writeUInt16LE(0, at: 32) // File comment length
                cdHeader.writeUInt16LE(0, at: 34) // Disk number start
                cdHeader.writeUInt16LE(0, at: 36) // Internal attributes
                cdHeader.writeUInt32LE(record.externalAttributes, at: 38)
                cdHeader.writeUInt32LE(record.localHeaderOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(record.localHeaderOffset), at: 42)

                try fileHandle.write(contentsOf: cdHeader)
                try fileHandle.write(contentsOf: nameData)
                if !extra.isEmpty { try fileHandle.write(contentsOf: extra) }
                currentOffset += UInt64(46 + nameData.count + extra.count)
            }

            let cdSize = currentOffset - cdStartOffset
            let totalRecords = UInt64(centralDirectoryEntries.count)
            let needsZip64EOCD = cdStartOffset >= 0xFFFF_FFFF
                || cdSize >= 0xFFFF_FFFF
                || totalRecords >= 0xFFFF

            if needsZip64EOCD {
                let zip64Offset = currentOffset
                var record = Data(count: 56)
                record.writeUInt32LE(0x06064b50, at: 0)
                record.writeUInt64LE(44, at: 4) // Size of record after this field
                record.writeUInt16LE(0x031e, at: 12) // Version made by
                record.writeUInt16LE(45, at: 14) // Version needed
                record.writeUInt32LE(0, at: 16) // Disk number
                record.writeUInt32LE(0, at: 20) // Disk with CD
                record.writeUInt64LE(totalRecords, at: 24)
                record.writeUInt64LE(totalRecords, at: 32)
                record.writeUInt64LE(cdSize, at: 40)
                record.writeUInt64LE(cdStartOffset, at: 48)
                try fileHandle.write(contentsOf: record)
                currentOffset += 56

                var locator = Data(count: 20)
                locator.writeUInt32LE(0x07064b50, at: 0)
                locator.writeUInt32LE(0, at: 4) // Disk with ZIP64 EOCD
                locator.writeUInt64LE(zip64Offset, at: 8)
                locator.writeUInt32LE(1, at: 16) // Total disks
                try fileHandle.write(contentsOf: locator)
                currentOffset += 20
            }

            var eocd = Data(count: 22)
            eocd.writeUInt32LE(0x06054b50, at: 0)
            eocd.writeUInt16LE(0, at: 4) // Disk number
            eocd.writeUInt16LE(0, at: 6) // Disk with CD
            eocd.writeUInt16LE(totalRecords >= 0xFFFF ? 0xFFFF : UInt16(totalRecords), at: 8)
            eocd.writeUInt16LE(totalRecords >= 0xFFFF ? 0xFFFF : UInt16(totalRecords), at: 10)
            eocd.writeUInt32LE(cdSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdSize), at: 12)
            eocd.writeUInt32LE(cdStartOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdStartOffset), at: 16)
            eocd.writeUInt16LE(0, at: 20) // Comment length

            try fileHandle.write(contentsOf: eocd)
            try fileHandle.synchronize()
            try fileHandle.close()
            verboseLog("[SideSign] Archive.Writer finalized with \(totalRecords) entries")
        }

        private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
            let calendar = Calendar(identifier: .gregorian)
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            let year = max(1980, comps.year ?? 1980) - 1980
            let month = comps.month ?? 1
            let day = comps.day ?? 1
            let hour = comps.hour ?? 0
            let minute = comps.minute ?? 0
            let second = comps.second ?? 0

            let dosDate = UInt16(((year & 0x7F) << 9) | ((month & 0x0F) << 5) | (day & 0x1F))
            let dosTime = UInt16(((hour & 0x1F) << 11) | ((minute & 0x3F) << 5) | ((second / 2) & 0x1F))
            return (dosDate, dosTime)
        }
    }

    public enum Error: Swift.Error, LocalizedError {
        case fileNotFound(URL)
        case corruptArchive(URL)
        /// Corrupt (or unsupported) with the entry and reason named, so a
        /// failure on a multi-GB game package is diagnosable from the
        /// alert alone instead of a bare "appears to be corrupt".
        case corruptEntry(URL, String)
        case readFailed(URL)
        case writeFailed(URL)
        case missingAppBundle(URL)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound(let url):
                return "File not found: \(url.lastPathComponent)"
            case .corruptArchive(let url):
                return "Archive appears to be corrupt: \(url.lastPathComponent)"
            case .corruptEntry(let url, let detail):
                return "Archive appears to be corrupt: \(url.lastPathComponent) (\(detail))"
            case .readFailed(let url):
                return "Failed to read archive: \(url.lastPathComponent)"
            case .writeFailed(let url):
                return "Failed to write archive: \(url.lastPathComponent)"
            case .missingAppBundle(let url):
                return "No .app bundle found inside \(url.lastPathComponent)"
            }
        }
    }
}

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        let idx = self.startIndex + offset
        let b0 = UInt16(self[idx])
        let b1 = UInt16(self[idx + 1])
        return b0 | (b1 << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let idx = self.startIndex + offset
        let b0 = UInt32(self[idx])
        let b1 = UInt32(self[idx + 1])
        let b2 = UInt32(self[idx + 2])
        let b3 = UInt32(self[idx + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        let idx = self.startIndex + offset
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(self[idx + i]) << (i * 8)
        }
        return value
    }

    mutating func writeUInt64LE(_ value: UInt64, at offset: Int) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { valBuf in
            let idx = self.startIndex + offset
            self.replaceSubrange(idx..<(idx + 8), with: valBuf)
        }
    }

    mutating func writeUInt16LE(_ value: UInt16, at offset: Int) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { valBuf in
            let idx = self.startIndex + offset
            self.replaceSubrange(idx..<(idx + 2), with: valBuf)
        }
    }

    mutating func writeUInt32LE(_ value: UInt32, at offset: Int) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { valBuf in
            let idx = self.startIndex + offset
            self.replaceSubrange(idx..<(idx + 4), with: valBuf)
        }
    }
}

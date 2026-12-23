//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import zlib

/// Reads the entries of a ZIP archive stored on the local file system.
///
/// The archive keeps a single file descriptor which is only read at explicit
/// offsets, so it can be used from several threads without locking. As the file
/// stays opened, the archive is still valid if the file is moved, deleted or
/// replaced. It is not memory-mapped because the app would crash if the file
/// was truncated.
///
/// See https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT
final class ZIPFileArchive: @unchecked Sendable {
    enum ArchiveError: Error {
        case notAZIP
        case invalidCentralDirectory
        case invalidEntry(String)
        case unsupportedEntry(String)
        case corruptedEntry(String)
    }

    struct Entry {
        /// Path exactly as stored in the central directory.
        let path: String
        /// Uncompressed length.
        let length: UInt64
        let compressedLength: UInt64

        fileprivate let method: UInt16
        /// Offset of the local header in the file.
        fileprivate let offset: UInt64

        var isDirectory: Bool {
            path.hasSuffix("/")
        }

        var isCompressed: Bool {
            method != 0
        }
    }

    private let descriptor: Int32
    private let fileLength: UInt64

    init(file: FileURL) throws {
        descriptor = Darwin.open(file.url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw ArchiveError.notAZIP
        }
        fileLength = UInt64(info.st_size)
    }

    deinit {
        Darwin.close(descriptor)
    }

    // MARK: - Central directory

    private static let endOfCentralDirectoryLength = 22
    private static let zip64LocatorLength = 20
    private static let zip64EndOfCentralDirectoryLength = 56
    private static let centralHeaderLength = 46
    private static let localHeaderLength = 30

    /// Reads the list of entries from the central directory.
    func readEntries() throws -> [Entry] {
        // The end of central directory record is followed by a comment of at
        // most 65,535 bytes.
        let tailLength = min(fileLength, UInt64(Self.endOfCentralDirectoryLength + Int(UInt16.max)))
        let tailOffset = fileLength - tailLength
        let tail = try read(at: tailOffset, length: Int(tailLength))

        var error = ArchiveError.notAZIP
        var position = tail.count - Self.endOfCentralDirectoryLength
        while position >= 0 {
            if tail.uint32(at: position) == 0x0605_4B50 {
                do {
                    return try readEntries(
                        endRecord: Data(tail[position ..< position + Self.endOfCentralDirectoryLength]),
                        at: tailOffset + UInt64(position)
                    )
                } catch ArchiveError.invalidCentralDirectory {
                    // The signature might be part of the comment.
                    error = .invalidCentralDirectory
                }
            }
            position -= 1
        }

        throw error
    }

    private func readEntries(endRecord: Data, at endOffset: UInt64) throws -> [Entry] {
        var directoryEnd = endOffset
        var length = UInt64(endRecord.uint32(at: 12))
        var offset = UInt64(endRecord.uint32(at: 16))

        if let (zip64Record, zip64Offset) = try readZIP64EndRecord(before: endOffset) {
            directoryEnd = zip64Offset
            length = zip64Record.uint64(at: 40)
            offset = zip64Record.uint64(at: 48)
        }

        // The directory is located from the end, because offsets are off when
        // data was prepended to the archive. The declared offset is used as a
        // fallback, if there's something between the directory and its end.
        var start = offset
        var prefix: UInt64 = 0
        if length <= directoryEnd, try isCentralHeader(at: directoryEnd - length) {
            start = directoryEnd - length
            prefix = start > offset ? start - offset : 0
        }
        guard start < directoryEnd else {
            // An empty archive has only an end record.
            guard length == 0, start == directoryEnd else {
                throw ArchiveError.invalidCentralDirectory
            }
            return []
        }
        guard try isCentralHeader(at: start) else {
            throw ArchiveError.invalidCentralDirectory
        }

        let directory = try read(at: start, length: Int(directoryEnd - start))
        guard directory.count >= Self.centralHeaderLength else {
            throw ArchiveError.invalidCentralDirectory
        }
        if prefix > 0, try !isLocalHeader(at: UInt64(directory.uint32(at: 42)) + prefix) {
            // The declared offset of the directory was wrong, but not
            // necessarily the ones of the entries.
            prefix = 0
        }
        return parseEntries(in: directory, prefix: prefix)
    }

    private func isCentralHeader(at offset: UInt64) throws -> Bool {
        try hasSignature(0x0201_4B50, at: offset)
    }

    private func isLocalHeader(at offset: UInt64) throws -> Bool {
        try hasSignature(0x0403_4B50, at: offset)
    }

    private func hasSignature(_ signature: UInt32, at offset: UInt64) throws -> Bool {
        let data = try read(at: offset, length: 4)
        return data.count == 4 && data.uint32(at: 0) == signature
    }

    /// Returns the ZIP64 end of central directory record and its offset, if the
    /// archive has one.
    private func readZIP64EndRecord(before endOffset: UInt64) throws -> (Data, UInt64)? {
        let locatorLength = UInt64(Self.zip64LocatorLength)
        let recordLength = UInt64(Self.zip64EndOfCentralDirectoryLength)
        guard endOffset >= locatorLength + recordLength else {
            return nil
        }
        let locator = try read(at: endOffset - locatorLength, length: Self.zip64LocatorLength)
        guard locator.count == Self.zip64LocatorLength, locator.uint32(at: 0) == 0x0706_4B50 else {
            return nil
        }

        // The declared offset is wrong when data was prepended to the archive,
        // but the record usually sits right before its locator.
        for offset in [locator.uint64(at: 8), endOffset - locatorLength - recordLength] where offset <= endOffset {
            let record = try read(at: offset, length: Self.zip64EndOfCentralDirectoryLength)
            if record.count == Self.zip64EndOfCentralDirectoryLength, record.uint32(at: 0) == 0x0606_4B50 {
                return (record, offset)
            }
        }
        return nil
    }

    private func parseEntries(in directory: Data, prefix: UInt64) -> [Entry] {
        var entries: [Entry] = []
        var position = 0

        while
            position + Self.centralHeaderLength <= directory.count,
            directory.uint32(at: position) == 0x0201_4B50
        {
            let pathStart = position + Self.centralHeaderLength
            let extraStart = pathStart + Int(directory.uint16(at: position + 28))
            let commentStart = extraStart + Int(directory.uint16(at: position + 30))
            guard commentStart <= directory.count else {
                break
            }

            var compressedLength = UInt64(directory.uint32(at: position + 20))
            var length = UInt64(directory.uint32(at: position + 24))
            var offset = UInt64(directory.uint32(at: position + 42))
            directory.readZIP64Fields(
                in: extraStart ..< commentStart,
                length: &length,
                compressedLength: &compressedLength,
                offset: &offset
            )

            let (fileOffset, overflow) = offset.addingReportingOverflow(prefix)
            let path = String(decoding: directory[pathStart ..< extraStart].prefix { $0 != 0 }, as: UTF8.self)
            if !path.isEmpty, !overflow {
                entries.append(Entry(
                    path: path,
                    length: length,
                    compressedLength: compressedLength,
                    method: directory.uint16(at: position + 10),
                    offset: fileOffset
                ))
            }

            position = commentStart + Int(directory.uint16(at: position + 32))
        }

        return entries
    }

    // MARK: - Reading entries

    /// Returns a reader located at the beginning of the `entry` content.
    func makeReader(for entry: Entry) throws -> EntryReader {
        // The encryption flag is ignored, as it is wrongly set by some tools.
        guard entry.method == 0 || entry.method == 8 else {
            throw ArchiveError.unsupportedEntry(entry.path)
        }

        // The lengths of the path and extra field may differ from the ones in
        // the central directory.
        let header = try read(at: entry.offset, length: Self.localHeaderLength)
        guard header.count == Self.localHeaderLength, header.uint32(at: 0) == 0x0403_4B50 else {
            throw ArchiveError.invalidEntry(entry.path)
        }
        let start = entry.offset
            + UInt64(Self.localHeaderLength)
            + UInt64(header.uint16(at: 26))
            + UInt64(header.uint16(at: 28))
        let available = fileLength - min(start, fileLength)

        return try entry.isCompressed
            ? InflatingReader(archive: self, entry: entry, start: start, available: available)
            : StoredReader(archive: self, entry: entry, start: start, available: available)
    }

    /// Reads the content of an entry from its beginning to its end.
    class EntryReader {
        fileprivate let archive: ZIPFileArchive
        fileprivate let entry: Entry
        /// Offset of the entry data in the file.
        fileprivate let start: UInt64
        /// Length of the entry data in the file.
        fileprivate let storedLength: UInt64

        /// Current offset in the uncompressed content.
        fileprivate(set) var offset: UInt64 = 0

        fileprivate init(archive: ZIPFileArchive, entry: Entry, start: UInt64, available: UInt64) throws {
            self.archive = archive
            self.entry = entry
            self.start = start
            storedLength = min(entry.compressedLength, available)
        }

        /// Moves forward to the given `offset`.
        func skip(to offset: UInt64) throws {
            fatalError("Must be overridden")
        }

        /// Reads up to `length` bytes, or less when reaching the end of the
        /// content.
        func read(length: UInt64) throws -> Data {
            fatalError("Must be overridden")
        }
    }

    private final class StoredReader: EntryReader {
        override func skip(to offset: UInt64) throws {
            self.offset = offset
        }

        override func read(length: UInt64) throws -> Data {
            guard offset < storedLength else {
                return Data()
            }
            let data = try archive.read(
                at: start + offset,
                length: Int(min(length, storedLength - offset))
            )
            offset += UInt64(data.count)
            return data
        }
    }

    private final class InflatingReader: EntryReader {
        /// Allocated because zlib requires its address to never change.
        private let stream: UnsafeMutablePointer<z_stream>
        private let input: UnsafeMutableRawBufferPointer
        /// Current offset in the compressed data.
        private var inputOffset: UInt64 = 0
        private var isFinished = false

        override init(archive: ZIPFileArchive, entry: Entry, start: UInt64, available: UInt64) throws {
            input = .allocate(
                byteCount: Int(max(1, min(entry.compressedLength, available, 256 * 1024))),
                alignment: 16
            )
            stream = .allocate(capacity: 1)
            stream.initialize(to: z_stream())
            try super.init(archive: archive, entry: entry, start: start, available: available)

            // Negative window bits are for a raw stream, without a zlib header.
            guard inflateInit2_(stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw ReadError.outOfMemory(nil)
            }
        }

        deinit {
            inflateEnd(stream)
            stream.deallocate()
            input.deallocate()
        }

        override func skip(to offset: UInt64) throws {
            guard offset > self.offset else {
                return
            }
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 16)
            defer { buffer.deallocate() }
            while offset > self.offset {
                let length = Int(min(UInt64(buffer.count), offset - self.offset))
                guard try inflate(to: UnsafeMutableRawBufferPointer(rebasing: buffer[..<length])) > 0 else {
                    return
                }
            }
        }

        override func read(length: UInt64) throws -> Data {
            // Deflate can't shrink data by more than 1032:1, which protects
            // from allocating an absurd length declared by a broken archive.
            let (maximumLength, overflow) = storedLength.multipliedReportingOverflow(by: 1032)
            let capacity = Int(min(length, overflow ? .max : maximumLength, UInt64(Int.max)))
            guard capacity > 0 else {
                return Data()
            }
            guard let bytes = malloc(capacity) else {
                throw ReadError.outOfMemory(nil)
            }
            do {
                let count = try inflate(to: UnsafeMutableRawBufferPointer(start: bytes, count: capacity))
                guard count > 0 else {
                    free(bytes)
                    return Data()
                }
                return Data(bytesNoCopy: bytes, count: count, deallocator: .free)
            } catch {
                free(bytes)
                throw error
            }
        }

        /// Fills `output` with the next uncompressed bytes.
        ///
        /// - Returns: The number of bytes written, which is lower than the size
        ///   of `output` only when reaching the end of the content.
        private func inflate(to output: UnsafeMutableRawBufferPointer) throws -> Int {
            var count = 0

            while count < output.count, !isFinished {
                if stream.pointee.avail_in == 0, inputOffset < storedLength {
                    let length = try archive.read(
                        at: start + inputOffset,
                        into: UnsafeMutableRawBufferPointer(
                            rebasing: input[..<Int(min(UInt64(input.count), storedLength - inputOffset))]
                        )
                    )
                    stream.pointee.next_in = input.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    stream.pointee.avail_in = UInt32(length)
                    inputOffset = length > 0 ? inputOffset + UInt64(length) : storedLength
                }

                let available = UInt32(clamping: output.count - count)
                stream.pointee.next_out = output.baseAddress!.advanced(by: count).assumingMemoryBound(to: UInt8.self)
                stream.pointee.avail_out = available
                let status = zlib.inflate(stream, Z_NO_FLUSH)
                let produced = Int(available - stream.pointee.avail_out)
                count += produced

                switch status {
                case Z_OK:
                    break
                case Z_STREAM_END:
                    isFinished = true
                case Z_BUF_ERROR where inputOffset >= storedLength:
                    // The compressed data is truncated, we return what we have.
                    isFinished = true
                case Z_MEM_ERROR:
                    throw ReadError.outOfMemory(nil)
                default:
                    throw ArchiveError.corruptedEntry(entry.path)
                }
            }

            offset += UInt64(count)
            return count
        }
    }

    // MARK: - File

    /// Reads up to `length` bytes at `offset`, or less when reaching the end of
    /// the file.
    private func read(at offset: UInt64, length: Int) throws -> Data {
        let length = Int(min(UInt64(length), fileLength - min(offset, fileLength)))
        var data = Data(count: length)
        let count = try data.withUnsafeMutableBytes { try read(at: offset, into: $0) }
        return count == length ? data : Data(data.prefix(count))
    }

    private func read(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var count = 0
        while count < buffer.count {
            let result = pread(
                descriptor,
                buffer.baseAddress!.advanced(by: count),
                buffer.count - count,
                off_t(offset) + off_t(count)
            )
            if result > 0 {
                count += result
            } else if result == 0 {
                break
            } else if errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return count
    }
}

/// Little-endian integers. The receiver must start at index 0.
private extension Data {
    func uint16(at offset: Int) -> UInt16 {
        integer(at: offset)
    }

    func uint32(at offset: Int) -> UInt32 {
        integer(at: offset)
    }

    func uint64(at offset: Int) -> UInt64 {
        integer(at: offset)
    }

    private func integer<T: FixedWidthInteger>(at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    /// Reads from the ZIP64 extra field the values which don't fit in the
    /// central header.
    func readZIP64Fields(
        in range: Range<Int>,
        length: inout UInt64,
        compressedLength: inout UInt64,
        offset: inout UInt64
    ) {
        let placeholder = UInt64(UInt32.max)
        guard length == placeholder || compressedLength == placeholder || offset == placeholder else {
            return
        }

        var position = range.lowerBound
        while position + 4 <= range.upperBound {
            var field = position + 4
            let end = field + Int(uint16(at: position + 2))
            guard end <= range.upperBound else {
                return
            }

            if uint16(at: position) == 0x0001 {
                func next(_ value: inout UInt64) {
                    if value == placeholder, field + 8 <= end {
                        value = uint64(at: field)
                        field += 8
                    }
                }
                next(&length)
                next(&compressedLength)
                next(&offset)
                return
            }
            position = end
        }
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

/// A ZIP ``Container`` reading an archive from the local file system.
///
/// The file is opened and its central directory read only once. Resources then
/// read their own part of the file without sharing any state, so any number of
/// them can be read at the same time.
final class ZIPFileContainer: Container, Loggable {
    enum MakeError: Error {
        case notAZIP
        case reading(ReadError)
    }

    static func make(file: FileURL) -> Result<ZIPFileContainer, MakeError> {
        do {
            let archive = try ZIPFileArchive(file: file)

            var entries = [RelativeURL: ZIPFileArchive.Entry]()
            for entry in try archive.readEntries() where !entry.isDirectory {
                // When a path is present several times, the last one wins: this
                // is how tools update an entry without rewriting the archive.
                if let url = RelativeURL(zipEntryPath: entry.path)?.normalized {
                    entries[url] = entry
                }
            }

            return .success(ZIPFileContainer(file: file, archive: archive, entries: entries))

        } catch ZIPFileArchive.ArchiveError.notAZIP {
            return .failure(.notAZIP)
        } catch {
            return .failure(.reading(.wrap(error) ?? .decoding(error)))
        }
    }

    private let file: FileURL
    private let archive: ZIPFileArchive
    private let entriesByURL: [RelativeURL: ZIPFileArchive.Entry]

    var sourceURL: AbsoluteURL? {
        file
    }

    let entries: Set<AnyURL>

    private init(file: FileURL, archive: ZIPFileArchive, entries: [RelativeURL: ZIPFileArchive.Entry]) {
        self.file = file
        self.archive = archive
        entriesByURL = entries
        self.entries = Set(entries.keys.map(\.anyURL))
    }

    subscript(url: any URLConvertible) -> (any Resource)? {
        guard
            let url = url.anyURL.relativeURL?.normalized,
            let entry = entriesByURL[url]
        else {
            return nil
        }
        return ZIPFileResource(archive: archive, entry: entry)
    }
}

/// A ``Resource`` providing access to a single entry of a ``ZIPFileArchive``.
private final class ZIPFileResource: Resource {
    private let archive: ZIPFileArchive
    private let entry: ZIPFileArchive.Entry

    init(archive: ZIPFileArchive, entry: ZIPFileArchive.Entry) {
        self.archive = archive
        self.entry = entry
    }

    let sourceURL: AbsoluteURL? = nil

    func estimatedLength() async -> ReadResult<UInt64?> {
        .success(entry.length)
    }

    func properties() async -> ReadResult<ResourceProperties> {
        .success(ResourceProperties {
            $0.filename = RelativeURL(path: entry.path)?.lastPathSegment
            $0.archive = ArchiveProperties(
                entryLength: entry.isCompressed ? entry.compressedLength : entry.length,
                isEntryCompressed: entry.isCompressed
            )
        })
    }

    func stream(range: Range<UInt64>?, consume: @escaping (Data) -> Void) async -> ReadResult<Void> {
        do {
            if let range {
                try consume(read(range: range))
            } else {
                try consume(archive.makeReader(for: entry).read(length: entry.length))
            }
            return .success(())
        } catch {
            return .failure(.wrap(error) ?? .decoding(error))
        }
    }

    /// Reader left where the last range ended, as a compressed entry can only
    /// be read forward from its beginning.
    private var reader: ZIPFileArchive.EntryReader?
    private let lock = NSLock()

    private func read(range: Range<UInt64>) throws -> Data {
        let range = range.clamped(to: 0 ..< entry.length)
        guard !range.isEmpty else {
            return Data()
        }

        // The reader is taken away while in use, so that a concurrent request
        // starts its own instead of waiting for this one.
        let previousReader = lock.withLock {
            defer { reader = nil }
            return reader
        }
        let reader = if let previousReader, previousReader.offset <= range.lowerBound {
            previousReader
        } else {
            try archive.makeReader(for: entry)
        }
        try reader.skip(to: range.lowerBound)
        let data = try reader.read(length: UInt64(range.count))
        lock.withLock { self.reader = reader }
        return data
    }
}

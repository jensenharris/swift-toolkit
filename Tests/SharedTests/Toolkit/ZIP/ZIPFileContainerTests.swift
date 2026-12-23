//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumShared
import XCTest

private let fixtures = Fixtures(path: "Archive")

class ZIPFileContainerTests: XCTestCase {
    private func container(for filename: String) async throws -> Container {
        try ZIPFileContainer.make(file: fixtures.url(for: filename)).get()
    }

    func testOpenSuccess() async throws {
        _ = try await container(for: "test.zip")
    }

    func testOpenNotFound() async {
        do {
            _ = try await container(for: "unknown.zip")
            XCTFail("Expected an error")
        } catch {}
    }

    func testOpenNotAZIP() async {
        do {
            _ = try await container(for: "not-a.zip")
            XCTFail("Expected an error")
        } catch {}
    }

    func testGetNonExistingEntry() async throws {
        let container = try await container(for: "test.zip")
        XCTAssertNil(try container[XCTUnwrap(AnyURL(path: "unknown"))])
    }

    func testEntries() async throws {
        let container = try await container(for: "test.zip")

        XCTAssertEqual(
            container.entries,
            try Set([
                XCTUnwrap(AnyURL(path: ".hidden")),
                XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt")),
                XCTUnwrap(AnyURL(path: "A folder/wasteland-cover.jpg")),
                XCTUnwrap(AnyURL(path: "root.txt")),
                XCTUnwrap(AnyURL(path: "uncompressed.jpg")),
                XCTUnwrap(AnyURL(path: "uncompressed.txt")),
                XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt")),
            ])
        )
    }

    func testResources() async throws {
        let container = try await container(for: "test.zip")

        try await AssertEntry(path: ".hidden", in: container, isCompressed: false, length: 0, originalLength: 0)
        try await AssertEntry(path: "A folder/Sub.folder%/file.txt", in: container, isCompressed: false, length: 20, originalLength: 20)
        try await AssertEntry(path: "A folder/wasteland-cover.jpg", in: container, isCompressed: true, length: 82374, originalLength: 103_477)
        try await AssertEntry(path: "root.txt", in: container, isCompressed: false, length: 0, originalLength: 0)
        try await AssertEntry(path: "uncompressed.jpg", in: container, isCompressed: false, length: 279_551, originalLength: 279_551)
        try await AssertEntry(path: "uncompressed.txt", in: container, isCompressed: false, length: 30, originalLength: 30)
        try await AssertEntry(path: "A folder/Sub.folder%/file-compressed.txt", in: container, isCompressed: true, length: 8659, originalLength: 29609)
    }

    func testReadCompressedEntry() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt"))])
        let data = try await entry.read().get()
        let string = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(string.count, 29609)
        XCTAssertTrue(string.hasPrefix("I'm inside\nthe ZIP."))
    }

    func testReadUncompressedEntry() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt"))])
        let data = try await entry.read().get()
        XCTAssertNotNil(data)
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            "I'm inside\nthe ZIP.\n"
        )
    }

    func testReadUncompressedRange() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file.txt"))])
        let data = try await entry.read(range: 14 ..< 20).get()
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            " ZIP.\n"
        )
    }

    func testReadCompressedRange() async throws {
        let container = try await container(for: "test.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt"))])
        let data = try await entry.read(range: 14 ..< 20).get()
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            " ZIP.\n"
        )
    }

    func testRandomCompressedRead() async throws {
        for _ in 0 ..< 100 {
            let container = try await container(for: "test.zip")
            let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/wasteland-cover.jpg"))])
            let length: UInt64 = 103_477
            let lower = UInt64.random(in: 0 ..< length - 100)
            let upper = UInt64.random(in: lower ..< length)
            let range = lower ..< upper
            _ = try await entry.read(range: range).get()
        }
    }

    func testRandomStoredRead() async throws {
        for _ in 0 ..< 100 {
            let container = try await container(for: "test.zip")
            let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "uncompressed.jpg"))])
            let length: UInt64 = 279_551
            let lower = UInt64.random(in: 0 ..< length - 100)
            let upper = UInt64.random(in: lower ..< length)
            let range = lower ..< upper
            _ = try await entry.read(range: range).get()
        }
    }

    /// Some archives (notably CBZ comics) carry spec-noncompliant entry names
    /// with a leading slash (e.g. `/001.jpg`). APPNOTE 4.4.17.1 mandates entry
    /// names be relative, so they must be normalized to slash-free relative
    /// URLs.
    func testEntriesWithLeadingSlashAreNormalized() async throws {
        let container = try await container(for: "leading-slash.zip")

        XCTAssertEqual(
            container.entries,
            try Set([
                XCTUnwrap(AnyURL(path: "root.txt")),
                XCTUnwrap(AnyURL(path: "folder/file.txt")),
                XCTUnwrap(AnyURL(path: "normal.txt")),
            ])
        )
    }

    func testReadEntryWithLeadingSlash() async throws {
        let container = try await container(for: "leading-slash.zip")
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "root.txt"))])
        let data = try await entry.read().get()
        XCTAssertEqual(
            String(data: data, encoding: .utf8),
            "I am at the forged root.\n"
        )
    }

    /// Requests of a web view are not made in order.
    func testReadRangesConcurrently() async throws {
        let container = try await container(for: "test.zip")
        for path in ["A folder/wasteland-cover.jpg", "uncompressed.jpg"] {
            let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: path))])
            let content = try await entry.read().get()

            await withTaskGroup(of: Void.self) { group in
                for _ in 0 ..< 100 {
                    let lower = Int.random(in: 0 ..< content.count)
                    let upper = Int.random(in: lower ..< content.count + 100)
                    group.addTask {
                        let data = try? await entry.read(range: UInt64(lower) ..< UInt64(upper)).get()
                        XCTAssertEqual(data, content[lower ..< min(upper, content.count)])
                    }
                }
            }
        }
    }

    func testDataAroundTheArchive() async throws {
        let junk = Data(repeating: 1, count: 1000)
        try await AssertReadable(junk + fixtures.data(at: "test.zip"))
        try await AssertReadable(fixtures.data(at: "test.zip") + junk)
    }

    func testInvalidOffsetOfTheCentralDirectory() async throws {
        var data = fixtures.data(at: "test.zip")
        let end = try XCTUnwrap(data.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        data[end + 16] ^= 1
        try await AssertReadable(data)
    }

    func testTruncatedArchive() throws {
        let data = fixtures.data(at: "test.zip")
        XCTAssertThrowsError(try container(containing: data.prefix(data.count / 2)))
    }

    /// This used to crash.
    func testCorruptedEntry() async throws {
        var data = fixtures.data(at: "test.zip")
        let name = try XCTUnwrap(data.range(of: Data("wasteland-cover.jpg".utf8)))
        for i in name.upperBound + 1000 ..< name.upperBound + 2000 {
            data[i] = 0xFF
        }

        let container = try container(containing: data)
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/wasteland-cover.jpg"))])
        let result = await entry.read()
        XCTAssertThrowsError(try result.get())
    }

    private func AssertReadable(_ data: Data) async throws {
        let container = try container(containing: data)
        XCTAssertEqual(container.entries.count, 7)
        let entry = try XCTUnwrap(try container[XCTUnwrap(AnyURL(path: "A folder/Sub.folder%/file-compressed.txt"))])
        let content = try await entry.read().get()
        XCTAssertEqual(content.count, 29609)
    }

    private func container(containing data: Data) throws -> Container {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        // The archive must stay readable even if the file is deleted.
        defer { try? FileManager.default.removeItem(at: url) }
        return try ZIPFileContainer.make(file: XCTUnwrap(FileURL(url: url))).get()
    }

    private func AssertEntry(
        path: String,
        in container: Container,
        isCompressed: Bool,
        length: UInt64,
        originalLength: UInt64
    ) async throws {
        let resource = try XCTUnwrap(container[AnyURL(path: path)!])

        let estimatedLength = try await resource.estimatedLength().get()
        XCTAssertEqual(estimatedLength, originalLength)

        let properties = try await resource.properties().get()
        XCTAssertEqual(
            properties.archive,
            ArchiveProperties(
                entryLength: length,
                isEntryCompressed: isCompressed
            )
        )
        XCTAssertEqual(properties.filename, RelativeURL(path: path)!.lastPathSegment)
    }
}

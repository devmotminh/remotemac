import CFreeRDP
@testable import RDPSession
import XCTest

final class FileListEncoderTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotemac-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private struct Descriptor: Equatable {
        var name: String
        var size: UInt64
        var isDirectory: Bool
    }

    /// Decodes a CLIPRDR_FILELIST with FreeRDP's own parser.
    private func parse(_ data: Data) throws -> [Descriptor] {
        var array: UnsafeMutablePointer<FILEDESCRIPTORW>?
        var count: UInt32 = 0
        let status = data.withUnsafeBytes { buffer in
            cliprdr_parse_file_list(buffer.bindMemory(to: BYTE.self).baseAddress, UInt32(buffer.count), &array, &count)
        }
        XCTAssertEqual(status, 0)
        guard let array else { return [] }
        defer { free(array) }
        return (0..<Int(count)).map { index in
            var descriptor = array[index]
            let name = withUnsafeBytes(of: &descriptor.cFileName) { raw -> String in
                let units = Array(raw.bindMemory(to: UInt16.self))
                return String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
            }
            let size = UInt64(descriptor.nFileSizeHigh) << 32 | UInt64(descriptor.nFileSizeLow)
            return Descriptor(name: name, size: size,
                              isDirectory: descriptor.dwFileAttributes & UInt32(FILE_ATTRIBUTE_DIRECTORY) != 0)
        }
    }

    private func encode(_ urls: [URL]) -> Data? {
        guard let clipboard = ClipboardCreate() else {
            XCTFail("ClipboardCreate failed")
            return nil
        }
        defer { ClipboardDestroy(clipboard) }
        let uriList = urls.map { $0.absoluteString + "\r\n" }.joined()
        return FileListEncoder.fileGroupDescriptor(uriList: uriList, clipboard: clipboard,
                                                   flags: UInt32(CB_STREAM_FILECLIP_ENABLED | CB_HUGE_FILE_SUPPORT_ENABLED))
    }

    func testEncodesFilesAndFoldersAndDecodesThem() throws {
        let file = directory.appendingPathComponent("Tài liệu.txt")
        try Data(repeating: 0x41, count: 1234).write(to: file)
        let folder = directory.appendingPathComponent("thư mục", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 7).write(to: folder.appendingPathComponent("con.txt"))

        let data = try XCTUnwrap(encode([file, folder]))
        let descriptors = try parse(data)

        XCTAssertEqual(descriptors.count, 3)
        let byName = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.name.precomposedStringWithCanonicalMapping, $0) })
        XCTAssertEqual(byName["Tài liệu.txt".precomposedStringWithCanonicalMapping],
                       Descriptor(name: "Tài liệu.txt", size: 1234, isDirectory: false))
        XCTAssertEqual(byName["thư mục".precomposedStringWithCanonicalMapping]?.isDirectory, true)
        let child = try XCTUnwrap(byName["thư mục\\con.txt".precomposedStringWithCanonicalMapping])
        XCTAssertEqual(child.size, 7)
        XCTAssertFalse(child.isDirectory)
    }

    func testSerializationRoundTripsThroughFreeRDP() throws {
        let file = directory.appendingPathComponent("a.bin")
        try Data(count: 5).write(to: file)
        let data = try XCTUnwrap(encode([file]))
        // cItems (UINT32) followed by one 592-byte FILEDESCRIPTORW.
        XCTAssertEqual(data.count, 4 + 592)
        XCTAssertEqual(data.prefix(4), Data([1, 0, 0, 0]))
        XCTAssertEqual(try parse(data), [Descriptor(name: "a.bin", size: 5, isDirectory: false)])
    }

    func testURIListNormalization() {
        XCTAssertEqual(FileListEncoder.normalizedURIList("file:///a/b/\nfile:///c%20d.txt\r\n\r\n"),
                       "file:///a/b\r\nfile:///c%20d.txt\r\n")
        XCTAssertEqual(FileListEncoder.normalizedURIList("file:///"), "file:///\r\n")
        XCTAssertEqual(FileListEncoder.normalizedURIList(""), "")
    }

    func testRejectsEmptyAndMissingFiles() {
        XCTAssertNil(encode([]))
        XCTAssertNil(encode([directory.appendingPathComponent("missing.txt")]))
    }
}

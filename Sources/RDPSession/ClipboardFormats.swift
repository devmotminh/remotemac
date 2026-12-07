import CFreeRDP
import Foundation

/// CF_UNICODETEXT conversion: UTF-16LE with a terminating NUL and CRLF line ends on the
/// Windows side, LF on the Mac side.
enum ClipboardText {
    static func encodeUnicodeText(_ text: String) -> Data {
        // Normalise every line end to CRLF without doubling existing ones.
        let windows = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        var data = Data(capacity: (windows.utf16.count + 1) * 2)
        for unit in windows.utf16 {
            withUnsafeBytes(of: unit.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: [0, 0])
        return data
    }

    static func decodeUnicodeText(_ data: Data) -> String? {
        var units: [UInt16] = []
        units.reserveCapacity(data.count / 2)
        var index = data.startIndex
        while index + 1 < data.endIndex {
            let unit = UInt16(data[index]) | UInt16(data[index + 1]) << 8
            if unit == 0 { break }
            units.append(unit)
            index += 2
        }
        let text = String(decoding: units, as: UTF16.self)
        return text.replacingOccurrences(of: "\r\n", with: "\n")
    }
}

/// Builds the FileGroupDescriptorW data for local files ([MS-RDPECLIP] 2.2.5.2.3.1) with
/// WinPR's clipboard, which expands folders the same way FreeRDP's file context does when it
/// later serves the FileContents requests for the same list.
enum FileListEncoder {
    static let formatName = "FileGroupDescriptorW"
    static let uriListName = "text/uri-list"

    /// Drops the trailing slash AppKit puts on folder URLs. WinPR names each top-level item
    /// after its last path component and can not look up "folder/", so one folder would
    /// otherwise fail the whole list. The channel applies it before the list reaches
    /// FreeRDP's file context too, so both sides enumerate the same paths.
    static func normalizedURIList(_ uriList: String) -> String {
        uriList.split(whereSeparator: \.isNewline)
            .map { line -> String in
                var uri = String(line)
                while uri.hasSuffix("/"), uri.count > "file:///".count { uri.removeLast() }
                return uri + "\r\n"
            }
            .joined()
    }

    /// - Parameters:
    ///   - uriList: text/uri-list with file:// URLs.
    ///   - clipboard: a WinPR clipboard used for the conversion (emptied afterwards).
    ///   - flags: the server's clipboard capability flags (CB_HUGE_FILE_SUPPORT_ENABLED etc.).
    static func fileGroupDescriptor(uriList: String, clipboard: OpaquePointer, flags: UInt32) -> Data? {
        FreeRDPLog.configure() // WinPR logs local file paths on errors
        ClipboardLock(clipboard)
        defer {
            _ = ClipboardEmpty(clipboard)
            ClipboardUnlock(clipboard)
        }

        let uriID = ClipboardRegisterFormat(clipboard, uriListName)
        let fileID = ClipboardRegisterFormat(clipboard, formatName)
        guard uriID != 0, fileID != 0 else { return nil }

        var bytes = Array(normalizedURIList(uriList).utf8)
        guard !bytes.isEmpty, bytes.count < Int(UInt32.max),
              ClipboardSetData(clipboard, uriID, &bytes, UInt32(bytes.count))
        else { return nil }

        var size: UInt32 = 0
        guard let descriptors = ClipboardGetData(clipboard, fileID, &size) else { return nil }
        defer { free(descriptors) }

        let count = Int(size) / MemoryLayout<FILEDESCRIPTORW>.stride
        guard count > 0 else { return nil }

        var output: UnsafeMutablePointer<BYTE>?
        var outputLength: UInt32 = 0
        let status = cliprdr_serialize_file_list_ex(flags, descriptors.assumingMemoryBound(to: FILEDESCRIPTORW.self),
                                                    UInt32(count), &output, &outputLength)
        guard status == 0, let output else { return nil }
        defer { free(output) }
        return Data(bytes: output, count: Int(outputLength))
    }
}

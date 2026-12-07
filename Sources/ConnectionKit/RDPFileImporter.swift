import Foundation

public enum RDPFileError: Error, LocalizedError, Equatable {
    case undecodable
    case missingHost

    public var errorDescription: String? {
        switch self {
        case .undecodable: return "The .rdp file could not be decoded as text."
        case .missingHost: return "The .rdp file has no 'full address'."
        }
    }
}

/// Parses `.rdp` text files. A saved password is never read (it is bound to the Windows account that wrote it).
public enum RDPFileImporter {
    public static func load(_ data: Data, name: String) throws -> ImportResult {
        let text = try decode(data)
        var values: [String: String] = [:]
        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            let parts = rawLine.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            values[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] = String(parts[2])
        }

        guard let address = values["full address"]?.trimmingCharacters(in: .whitespaces), !address.isEmpty else {
            throw RDPFileError.missingHost
        }
        let (host, addressPort) = ScreenSharingURL.splitHostPort(address)
        var settings = ConnectionSettings()
        settings.port = addressPort ?? values["server port"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .flatMap { (1...65535).contains($0) ? $0 : nil }

        if let user = values["username"]?.trimmingCharacters(in: .whitespaces), !user.isEmpty {
            if let slash = user.firstIndex(of: "\\") {
                let domain = String(user[..<slash])
                settings.domain = domain.isEmpty ? nil : domain
                let account = String(user[user.index(after: slash)...])
                settings.username = account.isEmpty ? nil : account
            } else {
                // user@domain is kept whole: it is the UPN the server expects.
                settings.username = user
            }
        }
        if settings.domain == nil, let domain = values["domain"]?.trimmingCharacters(in: .whitespaces), !domain.isEmpty {
            settings.domain = domain
        }
        if let mode = values["audiomode"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            settings.audio = (mode == 0)   // 0 = play on this computer; 1 = leave on remote; 2 = do not play
        }
        settings.clipboard = flag(values["redirectclipboard"])
        settings.dynamicResolution = flag(values["dynamic resolution"])

        let connection = Connection(name: name, kind: .rdp, host: host, settings: settings)
        return ImportResult(nodes: [.connection(connection)])
    }

    private static func flag(_ value: String?) -> Bool? {
        guard let n = value.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else { return nil }
        return n != 0
    }

    private static func decode(_ data: Data) throws -> String {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xFF, 0xFE]) {
            guard let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) else { throw RDPFileError.undecodable }
            return s
        }
        if bytes.starts(with: [0xFE, 0xFF]) {
            guard let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian) else { throw RDPFileError.undecodable }
            return s
        }
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            guard let s = String(data: data.dropFirst(3), encoding: .utf8) else { throw RDPFileError.undecodable }
            return s
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        throw RDPFileError.undecodable
    }
}

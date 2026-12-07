import Foundation

public enum ScreenSharingURL {
    /// Builds `vnc://user@host[:port]`. The username is percent-encoded; a password is never included.
    /// `host` may be a name, an IPv4 address, `host:port`, an IPv6 literal (bracketed or not), or `[v6]:port`.
    public static func make(host: String, username: String?) -> URL {
        let (hostPart, port) = splitHostPort(host.trimmingCharacters(in: .whitespacesAndNewlines))
        var text = "vnc://"
        if let user = username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
            text += (user.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "") + "@"
        }
        if hostPart.contains(":") {
            text += "[" + hostPart + "]"
        } else {
            text += hostPart.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? ""
        }
        if let port { text += ":\(port)" }
        return URL(string: text) ?? URL(string: "vnc://")!
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Returns the bare host (no brackets) and an optional port.
    static func splitHostPort(_ value: String) -> (String, Int?) {
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return (String(value.dropFirst()), nil) }
            let host = String(value[value.index(after: value.startIndex)..<close])
            let rest = value[value.index(after: close)...]
            if rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port) { return (host, port) }
            return (host, nil)
        }
        let colons = value.filter { $0 == ":" }.count
        if colons == 1, let idx = value.firstIndex(of: ":"),
           let port = Int(value[value.index(after: idx)...]), (1...65535).contains(port) {
            return (String(value[..<idx]), port)
        }
        return (value, nil)
    }
}

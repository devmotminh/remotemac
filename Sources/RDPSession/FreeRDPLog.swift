import CFreeRDP
import Foundation

/// FreeRDP logs to stdout by default, and its messages can include host and user names.
/// RDPSession silences it unless `REMOTEMAC_FREERDP_LOG` names a WLog level (TRACE, DEBUG,
/// INFO, WARN, ERROR, FATAL) for a local debugging run.
enum FreeRDPLog {
    private static let once: Void = {
        guard let root = WLog_GetRoot() else { return }
        if let level = ProcessInfo.processInfo.environment["REMOTEMAC_FREERDP_LOG"], !level.isEmpty {
            _ = WLog_SetStringLogLevel(root, level)
        } else {
            _ = WLog_SetLogLevel(root, DWORD(WLOG_OFF.rawValue))
        }
    }()

    static func configure() {
        _ = once
    }
}

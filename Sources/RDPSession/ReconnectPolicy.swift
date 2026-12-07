import CFreeRDP
import Foundation

/// When and how often a dropped session reconnects.
enum ReconnectPolicy {
    static let maximumAttempts = 10
    static let maximumDelay: TimeInterval = 30

    /// Delay before attempt `attempt` (1-based): 1, 2, 4, 8, 16, then 30 s.
    static func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 1 else { return 1 }
        let exponent = min(attempt - 1, 30)
        return min(pow(2, Double(exponent)), maximumDelay)
    }

    /// The whole schedule, one delay per attempt.
    static var schedule: [TimeInterval] {
        (1...maximumAttempts).map(delay(forAttempt:))
    }

    /// Whether a disconnect may be retried automatically. Only network drops qualify: never
    /// after a logoff, an administrator or user disconnect, a takeover by another connection,
    /// or rejected credentials (retrying those fights another client or locks the account).
    /// - Parameters:
    ///   - errorInfo: `freerdp_error_info` (the server's Set Error Info PDU).
    ///   - lastError: `freerdp_get_last_error`.
    static func isReconnectable(errorInfo: UInt32, lastError: UInt32) -> Bool {
        if SessionErrorMapper.isCredentialError(lastError) { return false }
        switch Int(lastError) {
        case RM_ERROR_CONNECT_CANCELLED, RM_ERROR_SERVER_DENIED_CONNECTION,
             RM_ERROR_INSUFFICIENT_PRIVILEGES:
            return false
        default:
            break
        }
        switch errorInfo {
        case UInt32(ERRINFO_SUCCESS):
            // No reason from the server: the transport broke.
            return true
        case UInt32(ERRINFO_GRAPHICS_SUBSYSTEM_FAILED):
            // The server hit a bug or resource limit; FreeRDP retries these as well.
            return true
        default:
            return false
        }
    }
}

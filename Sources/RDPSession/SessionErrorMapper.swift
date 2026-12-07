import CFreeRDP
import Foundation

/// Turns FreeRDP error codes into messages for `SessionState.failed` / `.disconnected`.
/// Messages never contain the host name or the user name.
enum SessionErrorMapper {
    static let certificateChangedMessage =
        "The server's certificate has changed since the last connection. This can mean someone is intercepting the connection. Connect only after confirming the new certificate is expected."

    /// TRUE when the server rejected the credentials (retrying them risks an account lockout).
    static func isCredentialError(_ lastError: UInt32) -> Bool {
        switch Int(lastError) {
        case RM_ERROR_AUTHENTICATION_FAILED, RM_ERROR_CONNECT_LOGON_FAILURE,
             RM_ERROR_CONNECT_WRONG_PASSWORD, RM_ERROR_CONNECT_ACCESS_DENIED,
             RM_ERROR_CONNECT_ACCOUNT_RESTRICTION, RM_ERROR_CONNECT_ACCOUNT_LOCKED_OUT,
             RM_ERROR_CONNECT_ACCOUNT_EXPIRED, RM_ERROR_CONNECT_ACCOUNT_DISABLED,
             RM_ERROR_CONNECT_CLIENT_REVOKED, RM_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED,
             RM_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS, RM_ERROR_CONNECT_PASSWORD_EXPIRED,
             RM_ERROR_CONNECT_PASSWORD_MUST_CHANGE, RM_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED:
            return true
        default:
            return false
        }
    }

    /// Message for a connection attempt that failed.
    static func connectFailureMessage(lastError: UInt32, errorInfo: UInt32, certificateRejected: Bool) -> String {
        if certificateRejected {
            return certificateChangedMessage
        }
        switch Int(lastError) {
        case RM_ERROR_AUTHENTICATION_FAILED, RM_ERROR_CONNECT_LOGON_FAILURE,
             RM_ERROR_CONNECT_WRONG_PASSWORD:
            return "The user name or password is incorrect."
        case RM_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
            return "A user name and password are required."
        case RM_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
            return "The account is locked out."
        case RM_ERROR_CONNECT_ACCOUNT_DISABLED:
            return "The account is disabled."
        case RM_ERROR_CONNECT_ACCOUNT_EXPIRED:
            return "The account has expired."
        case RM_ERROR_CONNECT_PASSWORD_EXPIRED, RM_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED,
             RM_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
            return "The password has expired and must be changed on the server."
        case RM_ERROR_CONNECT_ACCESS_DENIED, RM_ERROR_CONNECT_ACCOUNT_RESTRICTION,
             RM_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED, RM_ERROR_CONNECT_CLIENT_REVOKED,
             RM_ERROR_INSUFFICIENT_PRIVILEGES:
            return "The account is not allowed to sign in over Remote Desktop."
        case RM_ERROR_DNS_ERROR, RM_ERROR_DNS_NAME_NOT_FOUND:
            return "The host name could not be found."
        case RM_ERROR_CONNECT_FAILED, RM_ERROR_CONNECT_TRANSPORT_FAILED:
            return "The host is unreachable. Check the address, the port and that Remote Desktop is enabled."
        case RM_ERROR_TLS_CONNECT_FAILED:
            return "The secure connection to the host failed."
        case RM_ERROR_SECURITY_NEGO_CONNECT_FAILED, RM_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER:
            return "The host and this app could not agree on a security protocol (NLA/TLS)."
        case RM_ERROR_CONNECT_ACTIVATION_TIMEOUT:
            return "The host did not finish the connection in time."
        case RM_ERROR_CONNECT_TARGET_BOOTING:
            return "The host is still starting up. Try again shortly."
        case RM_ERROR_SERVER_DENIED_CONNECTION:
            return "The host refused the connection."
        case RM_ERROR_CONNECT_CANCELLED:
            return "The connection was cancelled."
        default:
            if let reason = disconnectReason(errorInfo: errorInfo) {
                return reason
            }
            return String(format: "The connection failed (error 0x%08X).", lastError)
        }
    }

    /// Message for an established session that ended, or nil when it ended without a reason
    /// worth showing.
    static func disconnectReason(errorInfo: UInt32) -> String? {
        switch errorInfo {
        case UInt32(ERRINFO_SUCCESS):
            return nil
        case UInt32(ERRINFO_RPC_INITIATED_DISCONNECT), UInt32(ERRINFO_RPC_INITIATED_DISCONNECT_BY_USER):
            return "An administrator or another user disconnected the session."
        case UInt32(ERRINFO_RPC_INITIATED_LOGOFF), UInt32(ERRINFO_LOGOFF_BY_USER):
            return "The session was logged off."
        case UInt32(ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION):
            return "The session was taken over by another connection."
        case UInt32(ERRINFO_IDLE_TIMEOUT):
            return "The session was disconnected after being idle."
        case UInt32(ERRINFO_LOGON_TIMEOUT):
            return "The session time limit was reached."
        case UInt32(ERRINFO_SERVER_DENIED_CONNECTION):
            return "The host refused the connection."
        case UInt32(ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES):
            return "The account is not allowed to sign in over Remote Desktop."
        case UInt32(ERRINFO_SERVER_FRESH_CREDENTIALS_REQUIRED):
            return "The host requires the password to be entered again."
        case UInt32(ERRINFO_OUT_OF_MEMORY):
            return "The host ran out of memory."
        default:
            return String(format: "The host ended the session (reason 0x%08X).", errorInfo)
        }
    }
}

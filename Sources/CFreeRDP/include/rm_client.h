#ifndef RM_CLIENT_H
#define RM_CLIENT_H

// C glue between FreeRDP and the Swift RDPSession module.
//
// FreeRDP extends its context by embedding it at the start of a larger struct and
// identifies callbacks by function pointer. Swift cannot express either, so this layer
// owns the context layout, the pointer class, the channel event subscriptions and an
// rdpsnd output wrapper, and forwards plain-data events to Swift through RMCallbacks.

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/error.h>
#include <freerdp/client/rdpsnd.h>
#include <winpr/synch.h>

#include <stdbool.h>

#ifdef __cplusplus
extern "C"
{
#endif

	/// Events forwarded to Swift. `owner` is the opaque pointer given to rm_client_context_new.
	/// Every callback runs on the session thread unless noted otherwise.
	typedef struct
	{
		/// Before a connect starts (PreConnect): return TRUE to cancel it. FreeRDP clears its
		/// abort event when a connect begins, so a cancel that arrived just before is seen here.
		bool (*should_abort)(void* owner);
		/// After the connection is established: create the framebuffer (gdi_init_ex).
		bool (*post_connect)(void* owner, freerdp* instance);
		/// On the final disconnect, after gdi_free.
		void (*post_disconnect)(void* owner);
		/// Certificate check (ExternalCertificateManagement). Return 1 to accept, 0 to reject.
		int (*verify_certificate)(void* owner, const BYTE* pem, size_t length, const char* host,
		                          UINT16 port, DWORD flags);
		/// A paint begins (GDI is about to write into the framebuffer).
		void (*begin_paint)(void* owner);
		/// A paint ended. `dirty` is FALSE when nothing changed.
		void (*end_paint)(void* owner, bool dirty, INT32 x, INT32 y, INT32 width, INT32 height);
		/// The server changed the desktop size (settings DesktopWidth/Height hold the new one).
		bool (*desktop_resize)(void* owner, rdpContext* context);
		/// A new cursor image, 32-bit BGRA with straight alpha, `width * 4` bytes per row.
		void (*pointer_set)(void* owner, const BYTE* bgra, UINT32 width, UINT32 height,
		                    UINT32 hotspotX, UINT32 hotspotY);
		/// The cursor is hidden (`hidden` TRUE) or the system default (`hidden` FALSE).
		void (*pointer_system)(void* owner, bool hidden);
		/// A channel was connected or disconnected (name, channel interface).
		void (*channel_connected)(void* owner, const char* name, void* iface);
		void (*channel_disconnected)(void* owner, const char* name, void* iface);
		/// FreeRDP closed its static channels and this one freed itself: on the final disconnect
		/// (after post_disconnect, so not forwarded then), and inside a reconnect through an RDS
		/// broker or a server redirection, which then create new channel objects. `iface` may
		/// already be freed: compare it, never dereference it. Every pointer kept from the closed
		/// channel set must be dropped.
		void (*channel_terminated)(void* owner, const char* name, void* iface);
	} RMCallbacks;

	/// Creates a FreeRDP client context whose callbacks forward to `callbacks`.
	/// Free with freerdp_client_context_free.
	WINPR_ATTR_NODISCARD
	rdpContext* rm_client_context_new(const RMCallbacks* callbacks, void* owner);

	/// Returns the owner pointer given to rm_client_context_new.
	void* rm_client_owner(rdpContext* context);

	/// Mutes or unmutes audio output of this session (silence is played while muted, so the
	/// audio channel keeps its timing).
	void rm_client_set_audio_muted(rdpContext* context, BOOL muted);

	/// Number of PCM bytes handed to the audio output since the context was created.
	UINT64 rm_client_audio_bytes_played(rdpContext* context);

	/// The framebuffer pixel format used for the IOSurface (32-bit BGRA).
	UINT32 rm_pixel_format_bgra32(void);

	/// Smoothed TCP round trip time of the session's socket in milliseconds, measured by the
	/// kernel, or 0 when it is not available. Call on the session thread.
	UINT32 rm_client_tcp_rtt_ms(rdpContext* context);

	/// FreeRDP error codes Swift needs (the macros that define them do not import).
	enum
	{
		RM_ERROR_SUCCESS = FREERDP_ERROR_SUCCESS,
		RM_ERROR_AUTHENTICATION_FAILED = FREERDP_ERROR_AUTHENTICATION_FAILED,
		RM_ERROR_CONNECT_LOGON_FAILURE = FREERDP_ERROR_CONNECT_LOGON_FAILURE,
		RM_ERROR_CONNECT_WRONG_PASSWORD = FREERDP_ERROR_CONNECT_WRONG_PASSWORD,
		RM_ERROR_CONNECT_ACCESS_DENIED = FREERDP_ERROR_CONNECT_ACCESS_DENIED,
		RM_ERROR_CONNECT_ACCOUNT_RESTRICTION = FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION,
		RM_ERROR_CONNECT_ACCOUNT_LOCKED_OUT = FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT,
		RM_ERROR_CONNECT_ACCOUNT_EXPIRED = FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED,
		RM_ERROR_CONNECT_ACCOUNT_DISABLED = FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED,
		RM_ERROR_CONNECT_CLIENT_REVOKED = FREERDP_ERROR_CONNECT_CLIENT_REVOKED,
		RM_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED = FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED,
		RM_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS =
		    FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS,
		RM_ERROR_CONNECT_PASSWORD_EXPIRED = FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED,
		RM_ERROR_CONNECT_PASSWORD_MUST_CHANGE = FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE,
		RM_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED =
		    FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED,
		RM_ERROR_DNS_ERROR = FREERDP_ERROR_DNS_ERROR,
		RM_ERROR_DNS_NAME_NOT_FOUND = FREERDP_ERROR_DNS_NAME_NOT_FOUND,
		RM_ERROR_CONNECT_FAILED = FREERDP_ERROR_CONNECT_FAILED,
		RM_ERROR_CONNECT_TRANSPORT_FAILED = FREERDP_ERROR_CONNECT_TRANSPORT_FAILED,
		RM_ERROR_TLS_CONNECT_FAILED = FREERDP_ERROR_TLS_CONNECT_FAILED,
		RM_ERROR_SECURITY_NEGO_CONNECT_FAILED = FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED,
		RM_ERROR_CONNECT_CANCELLED = FREERDP_ERROR_CONNECT_CANCELLED,
		RM_ERROR_INSUFFICIENT_PRIVILEGES = FREERDP_ERROR_INSUFFICIENT_PRIVILEGES,
		RM_ERROR_SERVER_DENIED_CONNECTION = FREERDP_ERROR_SERVER_DENIED_CONNECTION,
		RM_ERROR_CONNECT_ACTIVATION_TIMEOUT = FREERDP_ERROR_CONNECT_ACTIVATION_TIMEOUT,
		RM_ERROR_CONNECT_TARGET_BOOTING = FREERDP_ERROR_CONNECT_TARGET_BOOTING,
		RM_ERROR_CONNECT_KDC_UNREACHABLE = FREERDP_ERROR_CONNECT_KDC_UNREACHABLE,
		RM_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER =
		    FREERDP_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER,
	};

#ifdef __cplusplus
}
#endif

#endif /* RM_CLIENT_H */

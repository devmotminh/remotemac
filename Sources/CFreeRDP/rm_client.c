// C glue between FreeRDP and the Swift RDPSession module. See include/rm_client.h.

#include "rm_client.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netinet/tcp_fsm.h>

#include <freerdp/addin.h>
#include <freerdp/channels/rdpsnd.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/codec/color.h>
#include <freerdp/event.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>

/* Not declared in the installed headers unless WITH_CHANNELS is set, but exported by
 * libfreerdp-client3 (BUILTIN_CHANNELS). */
extern PVIRTUALCHANNELENTRY freerdp_channels_load_static_addin_entry(LPCSTR pszName,
                                                                     LPCSTR pszSubsystem,
                                                                     LPCSTR pszType,
                                                                     DWORD dwFlags);
/* The macOS rdpsnd backend built into libfreerdp-client3 (WITH_MACAUDIO). */
extern UINT VCAPITYPE
mac_freerdp_rdpsnd_client_subsystem_entry(PFREERDP_RDPSND_DEVICE_ENTRY_POINTS pEntryPoints);

/* The rdpsnd subsystem name that selects the muting wrapper around the macOS backend. */
static const char s_sound_subsystem[] = "remotemac";

typedef struct
{
	rdpClientContext common;
	void* owner;
	RMCallbacks callbacks;
	atomic_bool audioMuted;
	atomic_uint_fast64_t audioBytes;
} RMContext;

static RMContext* rm_context(rdpContext* context)
{
	return (RMContext*)context;
}

/* ---------------------------------------------------------------------------------------- */
/* Audio: wrap the macOS rdpsnd device so a hidden session plays silence.                   */
/* ---------------------------------------------------------------------------------------- */

typedef struct
{
	rdpsndDevicePlugin base;
	rdpsndDevicePlugin* inner;
} RMSoundDevice;

/* rdpsnd's own registration function; it is the same function for every plugin instance. */
static PREGISTERRDPSNDDEVICE s_register_sound_device = NULL;

static RMContext* rm_sound_context(rdpsndDevicePlugin* device)
{
	if (!device || !device->rdpsnd)
		return NULL;
	return (RMContext*)freerdp_rdpsnd_get_context(device->rdpsnd);
}

static BOOL rm_sound_format_supported(rdpsndDevicePlugin* device, const AUDIO_FORMAT* format)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	return d->inner->FormatSupported(d->inner, format);
}

static BOOL rm_sound_open(rdpsndDevicePlugin* device, const AUDIO_FORMAT* format, UINT32 latency)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	return d->inner->Open(d->inner, format, latency);
}

static UINT32 rm_sound_get_volume(rdpsndDevicePlugin* device)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	return d->inner->GetVolume(d->inner);
}

static BOOL rm_sound_set_volume(rdpsndDevicePlugin* device, UINT32 value)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	return d->inner->SetVolume(d->inner, value);
}

/* Returns the data to play: the original, or a zeroed copy (PCM silence) when muted. */
static const BYTE* rm_sound_select(rdpsndDevicePlugin* device, const BYTE* data, size_t size,
                                   BYTE** silence)
{
	*silence = NULL;
	RMContext* ctx = rm_sound_context(device);
	if (ctx)
	{
		atomic_fetch_add(&ctx->audioBytes, (uint_fast64_t)size);
		if (atomic_load(&ctx->audioMuted))
		{
			*silence = calloc(1, size ? size : 1);
			if (*silence)
				return *silence;
		}
	}
	return data;
}

static UINT rm_sound_play(rdpsndDevicePlugin* device, const BYTE* data, size_t size)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	BYTE* silence = NULL;
	const BYTE* out = rm_sound_select(device, data, size, &silence);
	const UINT rc = d->inner->Play(d->inner, out, size);
	free(silence);
	return rc;
}

static UINT rm_sound_play_ex(rdpsndDevicePlugin* device, const AUDIO_FORMAT* format,
                             const BYTE* data, size_t size)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	BYTE* silence = NULL;
	const BYTE* out = rm_sound_select(device, data, size, &silence);
	const UINT rc = d->inner->PlayEx(d->inner, format, out, size);
	free(silence);
	return rc;
}

static void rm_sound_close(rdpsndDevicePlugin* device)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	d->inner->Close(d->inner);
}

static void rm_sound_free(rdpsndDevicePlugin* device)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	if (d->inner && d->inner->Free)
		d->inner->Free(d->inner);
	free(d);
}

static BOOL rm_sound_default_format(rdpsndDevicePlugin* device, const AUDIO_FORMAT* desired,
                                    AUDIO_FORMAT* defaultFormat)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	return d->inner->DefaultFormat(d->inner, desired, defaultFormat);
}

static UINT rm_sound_server_format_announce(rdpsndDevicePlugin* device,
                                            const AUDIO_FORMAT* formats, size_t count)
{
	RMSoundDevice* d = (RMSoundDevice*)device;
	return d->inner->ServerFormatAnnounce(d->inner, formats, count);
}

static void rm_register_sound_device(rdpsndPlugin* rdpsnd, rdpsndDevicePlugin* inner)
{
	if (!inner || !s_register_sound_device)
		return;

	RMSoundDevice* d = calloc(1, sizeof(RMSoundDevice));
	if (!d)
	{
		/* Without the wrapper the session still plays sound, it just cannot be muted. */
		s_register_sound_device(rdpsnd, inner);
		return;
	}

	inner->rdpsnd = rdpsnd;
	d->inner = inner;
	/* Keep the optional entries optional: rdpsnd checks them for NULL. */
	d->base.FormatSupported = inner->FormatSupported ? rm_sound_format_supported : NULL;
	d->base.Open = inner->Open ? rm_sound_open : NULL;
	d->base.GetVolume = inner->GetVolume ? rm_sound_get_volume : NULL;
	d->base.SetVolume = inner->SetVolume ? rm_sound_set_volume : NULL;
	d->base.Play = inner->Play ? rm_sound_play : NULL;
	d->base.PlayEx = inner->PlayEx ? rm_sound_play_ex : NULL;
	d->base.Close = inner->Close ? rm_sound_close : NULL;
	d->base.Free = rm_sound_free;
	d->base.DefaultFormat = inner->DefaultFormat ? rm_sound_default_format : NULL;
	d->base.ServerFormatAnnounce =
	    inner->ServerFormatAnnounce ? rm_sound_server_format_announce : NULL;
	s_register_sound_device(rdpsnd, &d->base);
}

static UINT VCAPITYPE rm_sound_subsystem_entry(PFREERDP_RDPSND_DEVICE_ENTRY_POINTS pEntryPoints)
{
	if (!pEntryPoints)
		return ERROR_INVALID_PARAMETER;

	s_register_sound_device = pEntryPoints->pRegisterRdpsndDevice;
	FREERDP_RDPSND_DEVICE_ENTRY_POINTS wrapped = *pEntryPoints;
	wrapped.pRegisterRdpsndDevice = rm_register_sound_device;
	return mac_freerdp_rdpsnd_client_subsystem_entry(&wrapped);
}

/* Addin provider: our rdpsnd subsystem, everything else from the built-in table. */
static PVIRTUALCHANNELENTRY rm_addin_provider(LPCSTR pszName, LPCSTR pszSubsystem, LPCSTR pszType,
                                              DWORD dwFlags)
{
	if (pszName && pszSubsystem && (strcmp(pszName, RDPSND_CHANNEL_NAME) == 0) &&
	    (strcmp(pszSubsystem, s_sound_subsystem) == 0))
		return (PVIRTUALCHANNELENTRY)rm_sound_subsystem_entry;
	return freerdp_channels_load_static_addin_entry(pszName, pszSubsystem, pszType, dwFlags);
}

/* ---------------------------------------------------------------------------------------- */
/* Pointer                                                                                  */
/* ---------------------------------------------------------------------------------------- */

typedef struct
{
	rdpPointer pointer;
	BYTE* bgra;
} RMPointer;

/* [MS-RDPBCGR] 2.2.9.1.1.4.4: large pointers are at most 384x384. */
#define RM_MAX_POINTER_SIZE 384

static BOOL rm_pointer_new(rdpContext* context, rdpPointer* pointer)
{
	RMPointer* p = (RMPointer*)pointer;
	p->bgra = NULL;

	const UINT32 width = pointer->width;
	const UINT32 height = pointer->height;
	if ((width == 0) || (height == 0) || (width > RM_MAX_POINTER_SIZE) ||
	    (height > RM_MAX_POINTER_SIZE))
		return TRUE; /* shown as hidden */

	p->bgra = calloc((size_t)width * height, 4);
	if (!p->bgra)
		return FALSE;

	const gdiPalette* palette = context->gdi ? &context->gdi->palette : NULL;
	if (!freerdp_image_copy_from_pointer_data(p->bgra, PIXEL_FORMAT_BGRA32, width * 4, 0, 0, width,
	                                          height, pointer->xorMaskData, pointer->lengthXorMask,
	                                          pointer->andMaskData, pointer->lengthAndMask,
	                                          pointer->xorBpp, palette))
	{
		free(p->bgra);
		p->bgra = NULL;
		return FALSE;
	}
	return TRUE;
}

static void rm_pointer_free(WINPR_ATTR_UNUSED rdpContext* context, rdpPointer* pointer)
{
	RMPointer* p = (RMPointer*)pointer;
	free(p->bgra);
	p->bgra = NULL;
}

static BOOL rm_pointer_set(rdpContext* context, rdpPointer* pointer)
{
	RMContext* ctx = rm_context(context);
	RMPointer* p = (RMPointer*)pointer;
	if (!p->bgra)
	{
		if (ctx->callbacks.pointer_system)
			ctx->callbacks.pointer_system(ctx->owner, true);
		return TRUE;
	}
	if (ctx->callbacks.pointer_set)
		ctx->callbacks.pointer_set(ctx->owner, p->bgra, pointer->width, pointer->height,
		                           pointer->xPos, pointer->yPos);
	return TRUE;
}

static BOOL rm_pointer_set_null(rdpContext* context)
{
	RMContext* ctx = rm_context(context);
	if (ctx->callbacks.pointer_system)
		ctx->callbacks.pointer_system(ctx->owner, true);
	return TRUE;
}

static BOOL rm_pointer_set_default(rdpContext* context)
{
	RMContext* ctx = rm_context(context);
	if (ctx->callbacks.pointer_system)
		ctx->callbacks.pointer_system(ctx->owner, false);
	return TRUE;
}

static BOOL rm_pointer_set_position(WINPR_ATTR_UNUSED rdpContext* context,
                                    WINPR_ATTR_UNUSED UINT32 x, WINPR_ATTR_UNUSED UINT32 y)
{
	/* The server moving the cursor is not mirrored on the Mac: warping the local cursor
	 * would fight the user's own pointer. */
	return TRUE;
}

/* ---------------------------------------------------------------------------------------- */
/* Paint                                                                                    */
/* ---------------------------------------------------------------------------------------- */

static BOOL rm_begin_paint(rdpContext* context)
{
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;

	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;

	RMContext* ctx = rm_context(context);
	if (ctx->callbacks.begin_paint)
		ctx->callbacks.begin_paint(ctx->owner);
	return TRUE;
}

static BOOL rm_end_paint(rdpContext* context)
{
	RMContext* ctx = rm_context(context);
	rdpGdi* gdi = context->gdi;
	BOOL dirty = FALSE;
	INT32 x = 0;
	INT32 y = 0;
	INT32 w = 0;
	INT32 h = 0;

	if (gdi && gdi->primary && gdi->primary->hdc && gdi->primary->hdc->hwnd)
	{
		HGDI_RGN invalid = gdi->primary->hdc->hwnd->invalid;
		if (invalid && !invalid->null && (invalid->w > 0) && (invalid->h > 0))
		{
			dirty = TRUE;
			x = invalid->x;
			y = invalid->y;
			w = invalid->w;
			h = invalid->h;
		}
	}

	if (ctx->callbacks.end_paint)
		ctx->callbacks.end_paint(ctx->owner, dirty ? true : false, x, y, w, h);
	return TRUE;
}

static BOOL rm_desktop_resize(rdpContext* context)
{
	RMContext* ctx = rm_context(context);
	if (!ctx->callbacks.desktop_resize)
		return FALSE;
	return ctx->callbacks.desktop_resize(ctx->owner, context) ? TRUE : FALSE;
}

static BOOL rm_play_sound(WINPR_ATTR_UNUSED rdpContext* context,
                          WINPR_ATTR_UNUSED const PLAY_SOUND_UPDATE* play_sound)
{
	return TRUE;
}

static BOOL rm_keyboard_set_indicators(WINPR_ATTR_UNUSED rdpContext* context,
                                       WINPR_ATTR_UNUSED UINT16 led_flags)
{
	return TRUE;
}

static BOOL rm_keyboard_set_ime_status(WINPR_ATTR_UNUSED rdpContext* context,
                                       WINPR_ATTR_UNUSED UINT16 imeId,
                                       WINPR_ATTR_UNUSED UINT32 imeState,
                                       WINPR_ATTR_UNUSED UINT32 imeConvMode)
{
	return TRUE;
}

/* ---------------------------------------------------------------------------------------- */
/* Channels                                                                                 */
/* ---------------------------------------------------------------------------------------- */

static void rm_on_channel_connected(void* context, const ChannelConnectedEventArgs* e)
{
	/* GFX, geometry, video and ainput are wired by the common handler. */
	freerdp_client_OnChannelConnectedEventHandler(context, e);

	RMContext* ctx = rm_context((rdpContext*)context);
	if (ctx->callbacks.channel_connected)
		ctx->callbacks.channel_connected(ctx->owner, e->name, e->pInterface);
}

static void rm_on_channel_disconnected(void* context, const ChannelDisconnectedEventArgs* e)
{
	RMContext* ctx = rm_context((rdpContext*)context);
	if (ctx->callbacks.channel_disconnected)
		ctx->callbacks.channel_disconnected(ctx->owner, e->name, e->pInterface);

	freerdp_client_OnChannelDisconnectedEventHandler(context, e);
}

/* freerdp_channels_close() raises this for every static channel right after the channel freed
 * itself (CHANNEL_EVENT_TERMINATED). Besides the final disconnect, that happens inside a
 * reconnect through an RDS broker and inside a server redirection, which then load a new set
 * of channel objects. drdynvc also raises it for each dynamic channel it frees, on its own
 * thread, while the connection carries on: the receiver must look at e->name. e->pInterface
 * may already point to freed memory: it is only an identity. */
static void rm_on_channel_terminated(void* context, const ChannelTerminatedEventArgs* e)
{
	RMContext* ctx = rm_context((rdpContext*)context);
	if (ctx->callbacks.channel_terminated)
		ctx->callbacks.channel_terminated(ctx->owner, e->name, e->pInterface);
}

/* ---------------------------------------------------------------------------------------- */
/* Connection callbacks                                                                     */
/* ---------------------------------------------------------------------------------------- */

static BOOL rm_add_sound_channels(rdpSettings* settings)
{
	char sys[32] = { 0 };
	(void)snprintf(sys, sizeof(sys), "sys:%s", s_sound_subsystem);
	const char* const params[] = { RDPSND_CHANNEL_NAME, sys };

	/* Registered before the common channel loader runs, which then keeps these entries. */
	if (!freerdp_client_add_static_channel(settings, ARRAYSIZE(params), params))
		return FALSE;
	return freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(params), params);
}

static BOOL rm_pre_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	rdpSettings* settings = context->settings;
	RMContext* ctx = rm_context(context);

	if (ctx->callbacks.should_abort && ctx->callbacks.should_abort(ctx->owner))
	{
		freerdp_set_last_error_if_not(context, FREERDP_ERROR_CONNECT_CANCELLED);
		return FALSE;
	}

	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH) ||
	    !freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH))
		return FALSE;

	if (PubSub_SubscribeChannelConnected(context->pubSub, rm_on_channel_connected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(context->pubSub, rm_on_channel_disconnected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelTerminated(context->pubSub, rm_on_channel_terminated) < 0)
		return FALSE;

	if (freerdp_settings_get_bool(settings, FreeRDP_AudioPlayback))
	{
		if (!rm_add_sound_channels(settings))
			return FALSE;
	}
	return TRUE;
}

static BOOL rm_post_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	RMContext* ctx = rm_context(context);

	if (!ctx->callbacks.post_connect || !ctx->callbacks.post_connect(ctx->owner, instance))
		return FALSE;
	if (!context->gdi)
		return FALSE;

	rdpPointer pointer = { 0 };
	pointer.size = sizeof(RMPointer);
	pointer.New = rm_pointer_new;
	pointer.Free = rm_pointer_free;
	pointer.Set = rm_pointer_set;
	pointer.SetNull = rm_pointer_set_null;
	pointer.SetDefault = rm_pointer_set_default;
	pointer.SetPosition = rm_pointer_set_position;
	graphics_register_pointer(context->graphics, &pointer);

	rdpUpdate* update = context->update;
	update->BeginPaint = rm_begin_paint;
	update->EndPaint = rm_end_paint;
	update->DesktopResize = rm_desktop_resize;
	update->PlaySound = rm_play_sound;
	update->SetKeyboardIndicators = rm_keyboard_set_indicators;
	update->SetKeyboardImeStatus = rm_keyboard_set_ime_status;
	return TRUE;
}

static void rm_post_disconnect(freerdp* instance)
{
	if (!instance || !instance->context)
		return;

	rdpContext* context = instance->context;
	RMContext* ctx = rm_context(context);

	(void)PubSub_UnsubscribeChannelConnected(context->pubSub, rm_on_channel_connected);
	(void)PubSub_UnsubscribeChannelDisconnected(context->pubSub, rm_on_channel_disconnected);
	/* The final channel close follows PostDisconnect; the Swift side has released its channel
	 * references by then (post_disconnect below). */
	(void)PubSub_UnsubscribeChannelTerminated(context->pubSub, rm_on_channel_terminated);
	gdi_free(instance);

	if (ctx->callbacks.post_disconnect)
		ctx->callbacks.post_disconnect(ctx->owner);
}

static int rm_verify_x509(freerdp* instance, const BYTE* data, size_t length, const char* hostname,
                          UINT16 port, DWORD flags)
{
	RMContext* ctx = rm_context(instance->context);
	if (!ctx->callbacks.verify_certificate)
		return 0;
	return ctx->callbacks.verify_certificate(ctx->owner, data, length, hostname, port, flags);
}

/* Credentials come from the configuration only: there is no interactive prompt. */
static BOOL rm_authenticate(WINPR_ATTR_UNUSED freerdp* instance,
                            WINPR_ATTR_UNUSED char** username, WINPR_ATTR_UNUSED char** password,
                            WINPR_ATTR_UNUSED char** domain,
                            WINPR_ATTR_UNUSED rdp_auth_reason reason)
{
	return FALSE;
}

static BOOL rm_choose_smartcard(WINPR_ATTR_UNUSED freerdp* instance,
                                WINPR_ATTR_UNUSED SmartcardCertInfo** cert_list,
                                WINPR_ATTR_UNUSED DWORD count, WINPR_ATTR_UNUSED DWORD* choice,
                                WINPR_ATTR_UNUSED BOOL gateway)
{
	return FALSE;
}

static BOOL rm_present_gateway_message(WINPR_ATTR_UNUSED freerdp* instance,
                                       WINPR_ATTR_UNUSED UINT32 type,
                                       WINPR_ATTR_UNUSED BOOL isDisplayMandatory,
                                       BOOL isConsentMandatory, WINPR_ATTR_UNUSED size_t length,
                                       WINPR_ATTR_UNUSED const WCHAR* message)
{
	/* Consent cannot be given without a dialog. */
	return !isConsentMandatory;
}

static BOOL rm_get_access_token(WINPR_ATTR_UNUSED freerdp* instance,
                                WINPR_ATTR_UNUSED AccessTokenType tokenType,
                                WINPR_ATTR_UNUSED char** token, WINPR_ATTR_UNUSED size_t count,
                                ...)
{
	return FALSE;
}

static SSIZE_T rm_retry_dialog(WINPR_ATTR_UNUSED freerdp* instance,
                               WINPR_ATTR_UNUSED const char* what, WINPR_ATTR_UNUSED size_t current,
                               WINPR_ATTR_UNUSED void* userarg)
{
	/* Reconnects are scheduled by the Swift session with its own backoff. */
	return -1;
}

static int rm_logon_error_info(WINPR_ATTR_UNUSED freerdp* instance,
                               WINPR_ATTR_UNUSED UINT32 data, WINPR_ATTR_UNUSED UINT32 type)
{
	return 1;
}

static BOOL rm_client_new(freerdp* instance, WINPR_ATTR_UNUSED rdpContext* context)
{
	instance->PreConnect = rm_pre_connect;
	instance->PostConnect = rm_post_connect;
	instance->PostDisconnect = rm_post_disconnect;
	instance->VerifyX509Certificate = rm_verify_x509;
	instance->AuthenticateEx = rm_authenticate;
	instance->ChooseSmartcard = rm_choose_smartcard;
	instance->PresentGatewayMessage = rm_present_gateway_message;
	instance->GetAccessToken = rm_get_access_token;
	instance->RetryDialog = rm_retry_dialog;
	instance->LogonErrorInfo = rm_logon_error_info;
	return TRUE;
}

static void rm_client_free(WINPR_ATTR_UNUSED freerdp* instance,
                           WINPR_ATTR_UNUSED rdpContext* context)
{
}

rdpContext* rm_client_context_new(const RMCallbacks* callbacks, void* owner)
{
	if (!callbacks)
		return NULL;

	RDP_CLIENT_ENTRY_POINTS entry = { 0 };
	entry.Version = RDP_CLIENT_INTERFACE_VERSION;
	entry.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	entry.ContextSize = sizeof(RMContext);
	entry.ClientNew = rm_client_new;
	entry.ClientFree = rm_client_free;

	rdpContext* context = freerdp_client_context_new(&entry);
	if (!context)
		return NULL;

	/* freerdp_client_context_new installs the built-in provider every time; put ours (which
	 * delegates to it) back in front. */
	(void)freerdp_register_addin_provider(rm_addin_provider, 0);

	RMContext* ctx = rm_context(context);
	ctx->owner = owner;
	ctx->callbacks = *callbacks;
	return context;
}

void* rm_client_owner(rdpContext* context)
{
	return context ? rm_context(context)->owner : NULL;
}

void rm_client_set_audio_muted(rdpContext* context, BOOL muted)
{
	if (context)
		atomic_store(&rm_context(context)->audioMuted, muted ? true : false);
}

UINT64 rm_client_audio_bytes_played(rdpContext* context)
{
	if (!context)
		return 0;
	return (UINT64)atomic_load(&rm_context(context)->audioBytes);
}

UINT32 rm_pixel_format_bgra32(void)
{
	return PIXEL_FORMAT_BGRA32;
}

UINT32 rm_client_tcp_rtt_ms(rdpContext* context)
{
	if (!context)
		return 0;

	HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
	const DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles));
	for (DWORD i = 0; i < count; i++)
	{
		const int fd = GetEventFileDescriptor(handles[i]);
		if (fd < 0)
			continue;

		struct tcp_connection_info info = { 0 };
		socklen_t len = sizeof(info);
		if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &len) != 0)
			continue; /* not a TCP socket (an event pipe) */
		if (info.tcpi_state != TCPS_ESTABLISHED)
			continue;
		return info.tcpi_srtt;
	}
	return 0;
}

import AppKit
import CFreeRDP
import Foundation
import os

/// Clipboard diagnostics: format IDs, sizes and timings only, never clipboard contents.
private let clipboardLog = Logger(subsystem: "com.remotemac.app", category: "clipboard")

/// The cliprdr channel of one session: text (CF_UNICODETEXT), images (CF_DIB / CF_DIBV5 and
/// the registered "PNG" format) and files in both directions.
///
/// Files go through FreeRDP's CliprdrFileContext. Mac→Windows it serves the FileContents
/// requests from the local files. Windows→Mac it puts placeholder files on the pasteboard and
/// downloads a file's contents when an application (Finder) reads it.
///
/// Only an active channel announces or offers anything. An inactive one answers server
/// requests with a failure, so only the focused session sees the Mac clipboard.
///
/// The Mac clipboard is announced from the pasteboard types alone (activating a tab must not
/// pull another session's clipboard over its link). Its data is read when the server asks for
/// a format: from the writing session's server, off the main thread, when another RemoteMac
/// session wrote the pasteboard; otherwise from the pasteboard on the main thread.
///
/// Files: FreeRDP keeps the Windows→Mac file offer process-wide, and its uninit cancels that
/// offer whichever session made it. A normal reconnect therefore keeps the file context
/// initialised (FreeRDP keeps the channel object across it) and only invalidates this session's
/// own offer. The process-wide cancel happens when the session ends, and when a reconnect goes
/// through an RDS broker or a server redirection, which free the channel object the file context
/// uses: see `ClipboardChannelBinding`. A freed channel object is never touched.
///
/// Threads: cliprdr callbacks arrive on FreeRDP's cliprdr channel thread, channel attach and
/// detach on the session thread. Everything that touches the pasteboard runs on the main
/// thread. Server data requests are answered from `responseQueue`, which may wait for the main
/// thread; the main thread may wait for a server reply, but neither FreeRDP thread waits for
/// the main thread.
final class ClipboardChannel {
    private struct ServerFormat {
        var id: UInt32
        var name: String?
    }

    private final class PendingRequest {
        let done = DispatchSemaphore(value: 0)
        var data: Data?
        var answered = false
    }

    /// Where the announced Mac clipboard data comes from.
    private struct LocalSource {
        /// Set when another RemoteMac session wrote the pasteboard: its server holds the data.
        weak var session: ClipboardChannel?
        var isSession = false
        var generation = 0
    }

    /// Which session wrote the general pasteboard last.
    static let pasteboardOwners = PasteboardOwnerRegistry<ClipboardChannel>()

    static let pngFormatName = "PNG"
    static let utf8TextMime = "text/plain;charset=utf-8"
    /// How long a paste waits for the server's data (FreeRDP's TcpAckTimeout default).
    static let requestTimeout: TimeInterval = 9
    /// How long a reply to a timed-out request is still expected and dropped when it arrives.
    static let staleReplyLifetime: TimeInterval = requestTimeout * 3

    private let lock = NSLock()
    /// Serialises data requests: a server reply carries no request ID.
    private let requestLock = NSLock()
    /// Answers the server's data requests in order, off the cliprdr thread.
    private let responseQueue = DispatchQueue(label: "RemoteMac.RDPSession.clipboard", qos: .userInitiated)
    private let wClipboard: OpaquePointer
    /// The client-side ID of the registered "PNG" format, fixed for the channel's lifetime.
    private let pngFormatID: UInt32
    private var fileContext: OpaquePointer?
    /// Session thread only: the file context is bound to a channel (FreeRDP asserts on a
    /// file-offer reset while it is not).
    private var fileContextBound = false
    /// Created on the main thread when the channel first becomes active.
    private var pasteboard: PasteboardBridge?

    // Guarded by `lock`.
    /// The connected channel and the one parked across a reconnect.
    private var binding = ClipboardChannelBinding<UnsafeMutablePointer<CliprdrClientContext>>()
    private var cliprdr: UnsafeMutablePointer<CliprdrClientContext>? { binding.attached }
    private var monitorReady = false
    private var active = false
    private var serverFormats: [ServerFormat] = []
    private var serverGeneration = 0
    private var serverDataCache: [UInt32: Data] = [:]
    private var localSnapshot = LocalClipboardSnapshot()
    private var localSource = LocalSource()
    /// Changes with every announcement, so cached local data is never served for a newer one.
    private var localSerial = 0
    private var pending: PendingRequest?
    /// Replies still owed for requests that timed out: dropped when they arrive, so a late
    /// reply is never taken for the answer to the next request.
    private var staleReplies = StaleReplyLedger(lifetime: ClipboardChannel.staleReplyLifetime)
    /// Buffers handed to the file context; valid until the server clipboard changes.
    private var fileContextBuffers: [String: UnsafeMutableRawBufferPointer] = [:]
    private var fileContextGeneration = -1

    // `responseQueue` only: local data read for the announcement with serial `cacheSerial`.
    private var cacheSerial = -1
    private var cachedText: String??
    /// The announced image as PNG or TIFF bytes, and decoded for the DIB formats.
    private var cachedImageData: Data??
    private var cachedImage: CGImage??

    init?() {
        guard let clipboard = ClipboardCreate() else { return nil }
        wClipboard = clipboard
        pngFormatID = ClipboardRegisterFormat(clipboard, Self.pngFormatName)
        guard let file = cliprdr_file_context_new(Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        fileContext = file
        _ = cliprdr_file_context_set_locally_available(file, true)
    }

    deinit {
        // Freeing the file context waits for FreeRDP's process-wide file download queue, which
        // can take as long as a Finder copy from another session: never on the main thread.
        let file = fileContext
        let clipboard = wClipboard
        let buffers = Array(fileContextBuffers.values)
        DispatchQueue.global(qos: .utility).async {
            if let file { cliprdr_file_context_free(file) }
            ClipboardDestroy(clipboard)
            buffers.forEach { $0.deallocate() }
        }
    }

    // MARK: Channel lifecycle (session thread)

    func attach(_ context: UnsafeMutablePointer<CliprdrClientContext>) {
        guard let fileContext else { return }
        lock.lock()
        let release = binding.attach(context)
        monitorReady = false
        lock.unlock()
        perform(release, on: fileContext)

        context.pointee.MonitorReady = { ctx, _ in
            ClipboardChannel.from(ctx)?.handleMonitorReady() ?? UINT(ERROR_INTERNAL_ERROR)
        }
        context.pointee.ServerCapabilities = { ctx, caps in
            ClipboardChannel.from(ctx)?.handleServerCapabilities(caps) ?? UINT(ERROR_INTERNAL_ERROR)
        }
        context.pointee.ServerFormatList = { ctx, list in
            ClipboardChannel.from(ctx)?.handleServerFormatList(list) ?? UINT(ERROR_INTERNAL_ERROR)
        }
        context.pointee.ServerFormatListResponse = { _, _ in UINT(CHANNEL_RC_OK) }
        context.pointee.ServerFormatDataRequest = { ctx, request in
            ClipboardChannel.from(ctx)?.handleServerFormatDataRequest(request) ?? UINT(ERROR_INTERNAL_ERROR)
        }
        context.pointee.ServerFormatDataResponse = { ctx, response in
            ClipboardChannel.from(ctx)?.handleServerFormatDataResponse(response) ?? UINT(ERROR_INTERNAL_ERROR)
        }
        // Sets context->custom to the file context and installs the lock and FileContents
        // handlers.
        fileContextBound = cliprdr_file_context_init(fileContext, context)
    }

    /// The channel disconnected (it is still alive). `final` is false for a reconnect: the
    /// channel stays bound to the file context and only this session's own file offer is
    /// invalidated. Uninitialising would also cancel another session's pending file paste,
    /// because FreeRDP keeps that offer process-wide.
    func detach(_ context: UnsafeMutablePointer<CliprdrClientContext>, final: Bool) {
        lock.lock()
        let release = binding.detach(context, final: final)
        monitorReady = false
        staleReplies.reset()
        pending?.done.signal()
        lock.unlock()
        if let fileContext { perform(release, on: fileContext) }
        context.pointee.custom = nil
    }

    /// FreeRDP closed its static channels (a reconnect through an RDS broker or a server
    /// redirection): the channel objects are freed, so every reference to them is dropped
    /// without touching them. A new channel attaches when the connection comes back.
    func channelsTerminated() {
        lock.lock()
        let release = binding.channelsTerminated()
        monitorReady = false
        staleReplies.reset()
        pending?.done.signal()
        lock.unlock()
        if let fileContext { perform(release, on: fileContext) }
    }

    /// The session ends (session thread, before FreeRDP frees its channels): uninitialises a
    /// file context left bound to a channel parked by a reconnect that never connected again.
    func finishSession() {
        lock.lock()
        let release = binding.finish()
        lock.unlock()
        if let fileContext { perform(release, on: fileContext) }
    }

    private func perform(_ release: ClipboardChannelBinding<UnsafeMutablePointer<CliprdrClientContext>>.Release,
                         on fileContext: OpaquePointer) {
        switch release {
        case .none:
            break
        case let .uninit(channel):
            _ = cliprdr_file_context_uninit(fileContext, channel)
            fileContextBound = false
        case .uninitFileContextOnly:
            // No channel: FreeRDP then only cancels the file transfers and unbinds the file
            // context, without writing to the freed channel object.
            _ = cliprdr_file_context_uninit(fileContext, nil)
            fileContextBound = false
        case .invalidateOwnOffer:
            // Fails this session's own pending and later file downloads: the server clipboard
            // they came from went away with the connection.
            guard fileContextBound else { break }
            _ = cliprdr_file_context_notify_new_server_format_list(fileContext)
        }
    }

    /// Only the focused session's channel is active.
    func setActive(_ value: Bool) {
        DispatchQueue.main.async { [self] in
            lock.lock()
            active = value
            lock.unlock()
            let bridge = pasteboardBridge()
            if value {
                bridge.start(announceCurrent: true)
            } else {
                bridge.stop()
            }
        }
    }

    /// Stops polling the pasteboard (when the session ends).
    func shutdown() {
        DispatchQueue.main.async { [self] in
            lock.lock()
            active = false
            lock.unlock()
            pasteboard?.stop()
        }
    }

    private func pasteboardBridge() -> PasteboardBridge {
        dispatchPrecondition(condition: .onQueue(.main))
        if let pasteboard { return pasteboard }
        let bridge = PasteboardBridge()
        bridge.onLocalChange = { [weak self] in self?.announceLocalClipboard() }
        pasteboard = bridge
        return bridge
    }

    private static func from(_ context: UnsafeMutablePointer<CliprdrClientContext>?) -> ClipboardChannel? {
        guard let custom = context?.pointee.custom,
              let owner = cliprdr_file_context_get_context(OpaquePointer(custom))
        else { return nil }
        return Unmanaged<ClipboardChannel>.fromOpaque(owner).takeUnretainedValue()
    }

    // MARK: Server → client PDUs (session thread)

    private func handleMonitorReady() -> UINT {
        guard let fileContext else { return UINT(ERROR_INTERNAL_ERROR) }
        lock.lock()
        let context = cliprdr
        lock.unlock()
        guard let context, let send = context.pointee.ClientCapabilities else { return UINT(ERROR_INTERNAL_ERROR) }

        var general = CLIPRDR_GENERAL_CAPABILITY_SET()
        general.capabilitySetType = UInt16(CB_CAPSTYPE_GENERAL)
        general.capabilitySetLength = UInt16(CB_CAPSTYPE_GENERAL_LEN)
        general.version = UInt32(CB_CAPS_VERSION_2)
        general.generalFlags = UInt32(CB_USE_LONG_FORMAT_NAMES) | cliprdr_file_context_current_flags(fileContext)
        let rc: UINT = withUnsafeMutablePointer(to: &general) { pointer in
            pointer.withMemoryRebound(to: CLIPRDR_CAPABILITY_SET.self, capacity: 1) { set in
                var capabilities = CLIPRDR_CAPABILITIES()
                capabilities.cCapabilitiesSets = 1
                capabilities.capabilitySets = set
                return send(context, &capabilities)
            }
        }
        guard rc == CHANNEL_RC_OK else { return rc }

        lock.lock()
        monitorReady = true
        let isActive = active
        lock.unlock()
        // An inactive session announces nothing: an empty format list would clear the
        // server's clipboard. It announces when it becomes active.
        if isActive {
            DispatchQueue.main.async { [weak self] in self?.announceLocalClipboard() }
        }
        return UINT(CHANNEL_RC_OK)
    }

    private func handleServerCapabilities(_ capabilities: UnsafePointer<CLIPRDR_CAPABILITIES>?) -> UINT {
        guard let fileContext, let capabilities else { return UINT(ERROR_INVALID_PARAMETER) }
        var flags: UInt32 = 0
        if var cursor = capabilities.pointee.capabilitySets.map({ UnsafeRawPointer($0) }) {
            for _ in 0..<capabilities.pointee.cCapabilitiesSets {
                let set = cursor.assumingMemoryBound(to: CLIPRDR_CAPABILITY_SET.self).pointee
                if set.capabilitySetType == UInt16(CB_CAPSTYPE_GENERAL) {
                    flags = cursor.assumingMemoryBound(to: CLIPRDR_GENERAL_CAPABILITY_SET.self).pointee.generalFlags
                }
                guard set.capabilitySetLength > 0 else { break }
                cursor += Int(set.capabilitySetLength)
            }
        }
        return cliprdr_file_context_remote_set_flags(fileContext, flags) ? UINT(CHANNEL_RC_OK) : UINT(ERROR_INTERNAL_ERROR)
    }

    private func handleServerFormatList(_ list: UnsafePointer<CLIPRDR_FORMAT_LIST>?) -> UINT {
        guard let list, let fileContext else { return UINT(ERROR_INVALID_PARAMETER) }
        var formats: [ServerFormat] = []
        for index in 0..<Int(list.pointee.numFormats) {
            guard let format = list.pointee.formats?[index] else { continue }
            let name = format.formatName.map { String(cString: $0) }
            formats.append(ServerFormat(id: format.formatId, name: (name?.isEmpty ?? true) ? nil : name))
        }

        lock.lock()
        serverFormats = formats
        serverGeneration += 1
        serverDataCache = [:]
        let generation = serverGeneration
        let isActive = active
        let context = cliprdr
        lock.unlock()

        _ = cliprdr_file_context_notify_new_server_format_list(fileContext)

        var response = CLIPRDR_FORMAT_LIST_RESPONSE()
        response.common.msgType = UInt16(CB_FORMAT_LIST_RESPONSE.rawValue)
        response.common.msgFlags = UInt16(CB_RESPONSE_OK)
        let rc = context?.pointee.ClientFormatListResponse?(context, &response) ?? UINT(ERROR_INTERNAL_ERROR)

        if isActive {
            DispatchQueue.main.async { [weak self] in self?.offerServerClipboard(generation: generation) }
        }
        return rc
    }

    private func handleServerFormatDataRequest(_ request: UnsafePointer<CLIPRDR_FORMAT_DATA_REQUEST>?) -> UINT {
        guard let request else { return UINT(ERROR_INVALID_PARAMETER) }
        let formatID = request.pointee.requestedFormatId
        lock.lock()
        let isActive = active
        let snapshot = localSnapshot
        let source = localSource
        let serial = localSerial
        let context = cliprdr
        lock.unlock()
        guard let context else { return UINT(ERROR_INTERNAL_ERROR) }

        clipboardLog.info("server requested format \(formatID, privacy: .public) (active: \(isActive, privacy: .public))")
        // Answered later, in request order: reading the data may wait for the main thread or
        // for another session's server, and the cliprdr thread must keep running meanwhile.
        responseQueue.async { [self] in
            let start = ProcessInfo.processInfo.systemUptime
            let data = isActive ? localData(formatID: formatID, snapshot: snapshot, source: source, serial: serial) : nil
            sendFormatDataResponse(data, to: context)
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            let size = data.map { "\($0.count) bytes" } ?? "failure"
            clipboardLog.info("answered format \(formatID, privacy: .public): \(size, privacy: .public) in \(elapsed, privacy: .public) ms")
        }
        return UINT(CHANNEL_RC_OK)
    }

    private func sendFormatDataResponse(_ data: Data?, to context: UnsafeMutablePointer<CliprdrClientContext>) {
        var response = CLIPRDR_FORMAT_DATA_RESPONSE()
        response.common.msgType = UInt16(CB_FORMAT_DATA_RESPONSE.rawValue)
        let payload = data.flatMap { $0.count <= Int(UInt32.max) ? $0 : nil }
        response.common.msgFlags = UInt16(payload != nil ? CB_RESPONSE_OK : CB_RESPONSE_FAIL)
        // Under the lock, so the channel cannot be detached in between; a reply for a channel
        // that went away is dropped.
        lock.lock()
        defer { lock.unlock() }
        guard cliprdr == context, let send = context.pointee.ClientFormatDataResponse else { return }
        guard let payload else {
            _ = send(context, &response)
            return
        }
        payload.withUnsafeBytes { bytes in
            response.common.dataLen = UInt32(bytes.count)
            response.requestedFormatData = bytes.bindMemory(to: BYTE.self).baseAddress
            _ = send(context, &response)
        }
    }

    private func handleServerFormatDataResponse(_ response: UnsafePointer<CLIPRDR_FORMAT_DATA_RESPONSE>?) -> UINT {
        guard let response else { return UINT(ERROR_INVALID_PARAMETER) }
        lock.lock()
        defer { lock.unlock() }
        // A late reply after a timed-out request is dropped: failing here would end the
        // channel.
        if staleReplies.consumeReply(at: ProcessInfo.processInfo.systemUptime) {
            return UINT(CHANNEL_RC_OK)
        }
        guard let pending, !pending.answered else { return UINT(CHANNEL_RC_OK) }
        pending.answered = true
        let flags = UInt32(response.pointee.common.msgFlags)
        if flags & UInt32(CB_RESPONSE_OK) != 0, flags & UInt32(CB_RESPONSE_FAIL) == 0 {
            let length = Int(response.pointee.common.dataLen)
            if let bytes = response.pointee.requestedFormatData, length > 0 {
                pending.data = Data(bytes: bytes, count: length)
            } else {
                pending.data = Data()
            }
        }
        pending.done.signal()
        return UINT(CHANNEL_RC_OK)
    }

    // MARK: Mac → Windows

    /// Announces the Mac clipboard to the server (main thread). Reads the pasteboard types
    /// only, never its data.
    private func announceLocalClipboard() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let fileContext else { return }
        lock.lock()
        let ready = active && monitorReady
        lock.unlock()
        guard ready else { return }

        let snapshot = pasteboardBridge().snapshot {
            var size = 0
            guard let list = cliprdr_file_context_get_local_uri_list(fileContext, &size) else { return nil }
            defer { free(list) }
            let normalized = FileListEncoder.normalizedURIList(String(cString: list))
            return normalized.isEmpty ? nil : normalized
        }
        var source = LocalSource()
        if let owner = Self.pasteboardOwners.owner(forChangeCount: snapshot.changeCount), owner.owner !== self {
            source = LocalSource(session: owner.owner, isSession: true, generation: owner.generation)
        }
        sendFormatList(for: snapshot, source: source)
    }

    private func sendFormatList(for snapshot: LocalClipboardSnapshot, source: LocalSource) {
        guard let fileContext else { return }
        var formats: [(id: UInt32, name: String?)] = []
        if snapshot.hasText { formats.append((UInt32(CF_UNICODETEXT), nil)) }
        if snapshot.hasImage {
            // PNG keeps a screenshot at its compressed size (tens of kilobytes, against megabytes
            // for a bitmap), for the applications that read it (browsers, Office). Applications
            // that only read bitmaps still get CF_DIB / CF_DIBV5.
            if pngFormatID != 0 { formats.append((pngFormatID, Self.pngFormatName)) }
            formats.append((UInt32(CF_DIB), nil))
            formats.append((UInt32(CF_DIBV5), nil))
        }
        if snapshot.uriList != nil {
            formats.append((ClipboardRegisterFormat(wClipboard, FileListEncoder.formatName), FileListEncoder.formatName))
        }

        let names = formats.map { $0.name.flatMap { strdup($0) } }
        defer { names.forEach { free($0) } }
        var entries = zip(formats, names).map { CLIPRDR_FORMAT(formatId: $0.0.id, formatName: $0.1) }

        lock.lock()
        defer { lock.unlock() }
        localSnapshot = snapshot
        localSource = source
        localSerial += 1
        guard let context = cliprdr, let send = context.pointee.ClientFormatList else { return }
        entries.withUnsafeMutableBufferPointer { buffer in
            var list = CLIPRDR_FORMAT_LIST()
            list.common.msgType = UInt16(CB_FORMAT_LIST.rawValue)
            list.numFormats = UInt32(buffer.count)
            list.formats = buffer.baseAddress
            _ = send(context, &list)
        }
        clipboardLog.info("announced \(formats.map { String($0.id) }.joined(separator: ","), privacy: .public)")
        _ = cliprdr_file_context_notify_new_client_format_list(fileContext)
    }

    /// Converts the announced Mac clipboard to the format the server asked for (`responseQueue`).
    private func localData(formatID: UInt32, snapshot: LocalClipboardSnapshot, source: LocalSource, serial: Int) -> Data? {
        dispatchPrecondition(condition: .onQueue(responseQueue))
        if cacheSerial != serial {
            cacheSerial = serial
            cachedText = nil
            cachedImageData = nil
            cachedImage = nil
        }
        switch formatID {
        case UInt32(CF_UNICODETEXT):
            guard snapshot.hasText else { return nil }
            if cachedText == nil { cachedText = .some(localText(snapshot: snapshot, source: source)) }
            return cachedText.flatMap { $0 }.map(ClipboardText.encodeUnicodeText)
        case UInt32(CF_DIB), UInt32(CF_DIBV5):
            guard snapshot.hasImage else { return nil }
            guard let image = localImage(snapshot: snapshot, source: source) else { return nil }
            return formatID == UInt32(CF_DIB) ? try? DIBImage.encodeDIB(image) : try? DIBImage.encodeDIBV5(image)
        case pngFormatID:
            guard snapshot.hasImage, pngFormatID != 0 else { return nil }
            return localImageData(snapshot: snapshot, source: source).flatMap(DIBImage.pngData)
        default:
            guard let fileContext, let uriList = snapshot.uriList,
                  formatID == ClipboardGetFormatId(wClipboard, FileListEncoder.formatName)
            else { return nil }
            let updated: Bool = uriList.withCString { cString in
                cliprdr_file_context_update_client_data(fileContext, cString, strlen(cString))
            }
            guard updated else { return nil }
            return FileListEncoder.fileGroupDescriptor(uriList: uriList, clipboard: wClipboard,
                                                       flags: cliprdr_file_context_remote_get_flags(fileContext))
        }
    }

    /// The announced text: from the session that wrote it (its server, on this thread), or
    /// from the pasteboard (main thread).
    private func localText(snapshot: LocalClipboardSnapshot, source: LocalSource) -> String? {
        if source.isSession {
            return source.session?.serverText(generation: source.generation)
        }
        return DispatchQueue.main.sync { pasteboardBridge().text(changeCount: snapshot.changeCount) }
    }

    /// The announced image as PNG or TIFF bytes, read once per announcement (`responseQueue`):
    /// from the pasteboard (main thread), or encoded from the image of the session that wrote it.
    private func localImageData(snapshot: LocalClipboardSnapshot, source: LocalSource) -> Data? {
        if let cached = cachedImageData { return cached }
        let data: Data?
        if source.isSession {
            data = localImage(snapshot: snapshot, source: source).flatMap(DIBImage.png)
        } else {
            data = DispatchQueue.main.sync { pasteboardBridge().imageData(changeCount: snapshot.changeCount) }
        }
        cachedImageData = .some(data)
        return data
    }

    /// The announced image decoded for the bitmap formats, once per announcement
    /// (`responseQueue`). An image another session wrote comes straight from its server,
    /// without a PNG round trip.
    private func localImage(snapshot: LocalClipboardSnapshot, source: LocalSource) -> CGImage? {
        if let cached = cachedImage { return cached }
        let image = source.isSession
            ? source.session?.serverImage(generation: source.generation)
            : localImageData(snapshot: snapshot, source: source).flatMap(DIBImage.decodeImage)
        cachedImage = .some(image)
        return image
    }

    // MARK: Windows → Mac

    /// Puts the server clipboard on the pasteboard (main thread). Data is fetched when an
    /// application pastes it.
    private func offerServerClipboard(generation: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let fileContext else { return }
        lock.lock()
        let current = active && generation == serverGeneration
        let formats = serverFormats
        lock.unlock()
        guard current else { return }

        let textIDs: Set<UInt32> = [UInt32(CF_UNICODETEXT), UInt32(CF_TEXT), UInt32(CF_OEMTEXT)]
        let hasText = formats.contains { textIDs.contains($0.id) }
        let hasImage = formats.contains { $0.id == UInt32(CF_DIB) || $0.id == UInt32(CF_DIBV5) || $0.name == Self.pngFormatName }
        let hasFiles = formats.contains { $0.name == FileListEncoder.formatName }
        let bridge = pasteboardBridge()

        if hasFiles {
            var mimes = [FileListEncoder.uriListName]
            if hasText { mimes.append(Self.utf8TextMime) }
            let cStrings = mimes.map { strdup($0) }
            defer { cStrings.forEach { free($0) } }
            var pointers = cStrings.map { UnsafePointer<CChar>($0) }
            let offered = pointers.withUnsafeMutableBufferPointer { buffer in
                cliprdr_file_context_set_local_clipboard_data(fileContext, fileContextDataCallback,
                                                              Unmanaged.passUnretained(self).toOpaque(),
                                                              buffer.baseAddress, buffer.count)
            }
            if offered {
                Self.pasteboardOwners.record(owner: self, generation: generation, changeCount: bridge.markOwnWrite())
                return
            }
        }

        var types: [NSPasteboard.PasteboardType] = []
        if hasText { types.append(.string) }
        if hasImage { types += [.png, .tiff] }
        let changeCount = bridge.offer(types: types) { [weak self] type in
            self?.serverData(for: type, generation: generation)
        }
        if let changeCount {
            Self.pasteboardOwners.record(owner: self, generation: generation, changeCount: changeCount)
        }
    }

    private func serverData(for type: NSPasteboard.PasteboardType, generation: Int) -> Data? {
        switch type {
        case .string:
            return serverText(generation: generation).map { Data($0.utf8) }
        case .png:
            return serverImage(generation: generation).flatMap(DIBImage.png)
        case .tiff:
            return serverImage(generation: generation).flatMap(DIBImage.tiff)
        default:
            return nil
        }
    }

    private func serverText(generation: Int) -> String? {
        requestServerFormat(UInt32(CF_UNICODETEXT), generation: generation).flatMap(ClipboardText.decodeUnicodeText)
    }

    private func serverImage(generation: Int) -> CGImage? {
        lock.lock()
        let formats = serverFormats
        lock.unlock()
        if let png = formats.first(where: { $0.name == Self.pngFormatName }),
           let data = requestServerFormat(png.id, generation: generation),
           let image = DIBImage.decodeImage(data) {
            return image
        }
        for id in [UInt32(CF_DIBV5), UInt32(CF_DIB)] where formats.contains(where: { $0.id == id }) {
            if let data = requestServerFormat(id, generation: generation), let image = try? DIBImage.decode(data) {
                return image
            }
        }
        return nil
    }

    /// Asks the server for one format and waits for the reply (never on a FreeRDP thread).
    private func requestServerFormat(_ formatID: UInt32, generation: Int) -> Data? {
        lock.lock()
        if generation != serverGeneration {
            lock.unlock()
            return nil
        }
        if let cached = serverDataCache[formatID] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        requestLock.lock()
        defer { requestLock.unlock() }

        let request = PendingRequest()
        lock.lock()
        guard let context = cliprdr, let send = context.pointee.ClientFormatDataRequest else {
            lock.unlock()
            return nil
        }
        pending = request
        var pdu = CLIPRDR_FORMAT_DATA_REQUEST()
        pdu.common.msgType = UInt16(CB_FORMAT_DATA_REQUEST.rawValue)
        pdu.requestedFormatId = formatID
        let rc = send(context, &pdu)
        lock.unlock()

        let timedOut = rc == CHANNEL_RC_OK && request.done.wait(timeout: .now() + Self.requestTimeout) == .timedOut

        lock.lock()
        defer { lock.unlock() }
        if timedOut && !request.answered && cliprdr == context {
            staleReplies.owe(at: ProcessInfo.processInfo.systemUptime)
        }
        pending = nil
        if let data = request.data, generation == serverGeneration {
            serverDataCache[formatID] = data
        }
        return request.data
    }

    /// Data for FreeRDP's file context, which offers the files and requests the other types
    /// on paste. The returned buffer stays valid until the server clipboard changes.
    fileprivate func fileContextData(mime: String, size: UnsafeMutablePointer<Int>) -> UnsafeRawPointer? {
        size.pointee = 0
        lock.lock()
        let generation = serverGeneration
        let formats = serverFormats
        if fileContextGeneration != generation {
            for buffer in fileContextBuffers.values { buffer.deallocate() }
            fileContextBuffers = [:]
            fileContextGeneration = generation
        }
        if let cached = fileContextBuffers[mime] {
            lock.unlock()
            size.pointee = cached.count
            return UnsafeRawPointer(cached.baseAddress)
        }
        lock.unlock()

        let data: Data?
        switch mime {
        case FileListEncoder.formatName:
            data = formats.first { $0.name == FileListEncoder.formatName }
                .flatMap { requestServerFormat($0.id, generation: generation) }
        case Self.utf8TextMime, "text/plain":
            data = serverText(generation: generation).map { Data($0.utf8) }
        case "image/png":
            data = serverImage(generation: generation).flatMap(DIBImage.png)
        case "image/tiff":
            data = serverImage(generation: generation).flatMap(DIBImage.tiff)
        default:
            data = nil
        }
        guard let data, !data.isEmpty else { return nil }

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: data.count, alignment: 8)
        data.copyBytes(to: buffer)
        lock.lock()
        defer { lock.unlock() }
        guard generation == fileContextGeneration else {
            buffer.deallocate()
            return nil
        }
        fileContextBuffers[mime]?.deallocate()
        fileContextBuffers[mime] = buffer
        size.pointee = buffer.count
        return UnsafeRawPointer(buffer.baseAddress)
    }
}

/// C entry point for `cliprdr_file_context_set_local_clipboard_data`.
private let fileContextDataCallback: cliprdr_file_context_data_fkt = { userdata, mime, size in
    guard let userdata, let mime, let size else { return nil }
    let channel = Unmanaged<ClipboardChannel>.fromOpaque(userdata).takeUnretainedValue()
    return channel.fileContextData(mime: String(cString: mime), size: size)
}

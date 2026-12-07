import AppKit
import Foundation

/// What the Mac clipboard held when it was announced to the server. Built from the pasteboard
/// types only: no data is read until the server asks for a format.
struct LocalClipboardSnapshot: Equatable {
    var hasText = false
    var hasImage = false
    /// The copied files as text/uri-list (CRLF separated file:// URLs).
    var uriList: String?
    /// The pasteboard change count the snapshot describes.
    var changeCount = 0

    var isEmpty: Bool { !hasText && !hasImage && uriList == nil }
}

/// The only place RDPSession touches NSPasteboard. Main thread only.
final class PasteboardBridge {
    private let pasteboard: NSPasteboard
    private var lastSeenChangeCount: Int
    /// Change count of the latest pasteboard contents this session wrote itself.
    private var ownChangeCount: Int?
    private var timer: Timer?
    /// Keeps the provider of the latest offer (NSPasteboardItem retains it too).
    private var provider: LazyProvider?

    /// Called when another application changed the pasteboard.
    var onLocalChange: (() -> Void)?

    static let pollInterval: TimeInterval = 0.25

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        lastSeenChangeCount = pasteboard.changeCount
    }

    deinit {
        timer?.invalidate()
    }

    /// Starts polling the change count. With `announceCurrent`, the current contents count as
    /// a change (when the session becomes the active one), unless this session wrote them.
    func start(announceCurrent: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        timer?.invalidate()
        if announceCurrent {
            lastSeenChangeCount = -1
        }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        poll()
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        timer?.invalidate()
        timer = nil
    }

    /// Records that the current pasteboard contents were written by this session and returns
    /// their change count.
    @discardableResult
    func markOwnWrite() -> Int {
        let count = pasteboard.changeCount
        ownChangeCount = count
        lastSeenChangeCount = count
        return count
    }

    /// Offers server data lazily: each type is fetched only when an application pastes it.
    /// Returns the change count of the new contents, or nil when nothing was written.
    @discardableResult
    func offer(types: [NSPasteboard.PasteboardType], data: @escaping (NSPasteboard.PasteboardType) -> Data?) -> Int? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !types.isEmpty else { return nil }
        let provider = LazyProvider(fetch: data)
        let item = NSPasteboardItem()
        guard item.setDataProvider(provider, forTypes: types) else { return nil }
        // Clears the pasteboard. Keep the copy on this Mac: Universal Clipboard would read every type right away.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([item]) else { return nil }
        self.provider = provider
        return markOwnWrite()
    }

    private func poll() {
        let count = pasteboard.changeCount
        guard count != lastSeenChangeCount else { return }
        lastSeenChangeCount = count
        guard count != ownChangeCount else { return }
        onLocalChange?()
    }

    /// Describes the pasteboard from its types alone. Reading data here would run the lazy
    /// provider of whoever wrote it (another session's provider downloads from its server),
    /// so the data is read only when the server asks for it. `uriList` is called only when
    /// the pasteboard holds file URLs, which are written eagerly.
    func snapshot(uriList: () -> String?) -> LocalClipboardSnapshot {
        dispatchPrecondition(condition: .onQueue(.main))
        let types = Set(pasteboard.types ?? [])
        var result = LocalClipboardSnapshot(changeCount: pasteboard.changeCount)
        result.uriList = types.contains(.fileURL) ? uriList() : nil
        result.hasText = types.contains(.string)
        // A Finder copy also carries the file icon as an image; announce only the files.
        result.hasImage = result.uriList == nil && (types.contains(.png) || types.contains(.tiff))
        return result
    }

    /// The pasteboard text, or nil when the pasteboard no longer holds the contents with
    /// `changeCount`.
    func text(changeCount: Int) -> String? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard pasteboard.changeCount == changeCount else { return nil }
        return pasteboard.string(forType: .string)
    }

    /// The pasteboard image as PNG or TIFF data, or nil when the pasteboard no longer holds the
    /// contents with `changeCount`.
    func imageData(changeCount: Int) -> Data? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard pasteboard.changeCount == changeCount else { return nil }
        return pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
    }

    private final class LazyProvider: NSObject, NSPasteboardItemDataProvider {
        private let fetch: (NSPasteboard.PasteboardType) -> Data?

        init(fetch: @escaping (NSPasteboard.PasteboardType) -> Data?) {
            self.fetch = fetch
        }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            guard let data = fetch(type) else { return }
            if type == .string, let text = String(data: data, encoding: .utf8) {
                item.setString(text, forType: type)
            } else {
                item.setData(data, forType: type)
            }
        }
    }
}

/// Remembers which session wrote the pasteboard contents with a given change count, so a
/// session that announces those contents can fetch them from the writer's server off the main
/// thread instead of through the writer's lazy pasteboard provider on the main thread.
final class PasteboardOwnerRegistry<Owner: AnyObject> {
    struct Entry {
        weak var owner: Owner?
        var generation: Int
        var changeCount: Int
    }

    private let lock = NSLock()
    private var latest: Entry?

    func record(owner: Owner, generation: Int, changeCount: Int) {
        lock.lock()
        latest = Entry(owner: owner, generation: generation, changeCount: changeCount)
        lock.unlock()
    }

    /// The live session that wrote exactly the contents with `changeCount`, with the server
    /// clipboard generation it offered.
    func owner(forChangeCount changeCount: Int) -> (owner: Owner, generation: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let latest, latest.changeCount == changeCount, let owner = latest.owner else { return nil }
        return (owner, latest.generation)
    }
}

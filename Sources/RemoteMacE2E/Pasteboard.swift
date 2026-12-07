import AppKit
import Foundation

/// General-pasteboard helpers. The user's pasteboard is saved before a run and restored after.
enum Pasteboard {
    static var general: NSPasteboard { .general }

    /// Copies every item and type now, and puts them back on exit.
    static func saveAndRestoreOnExit() {
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (general.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        Cleanup.shared.add("restore pasteboard") {
            general.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { general.writeObjects(items) }
        }
    }

    static func setString(_ text: String) {
        general.clearContents()
        general.setString(text, forType: .string)
    }

    static func string() -> String? { general.string(forType: .string) }

    /// This process's general-pasteboard access setting (macOS 15.4+), for diagnostics: an
    /// unattended run cannot answer a "paste from other apps" prompt.
    static var accessBehaviorDescription: String {
        guard #available(macOS 15.4, *) else { return "not applicable before macOS 15.4" }
        switch general.accessBehavior {
        case .default: return "default"
        case .ask: return "ask (System Settings > Privacy & Security > Paste from Other Apps)"
        case .alwaysAllow: return "always allow"
        case .alwaysDeny: return "always deny (System Settings > Privacy & Security > Paste from Other Apps)"
        @unknown default: return "unknown (\(general.accessBehavior.rawValue))"
        }
    }

    /// Waits for the pasteboard to change after `changeCount` and for `accept` to hold.
    static func waitForChange(after changeCount: Int, timeout: TimeInterval, accept: () -> Bool = { true }) -> Bool {
        spin(timeout) { general.changeCount != changeCount && accept() }
    }

    /// Writes a sentinel, then runs `copy` and returns the text that replaced the sentinel
    /// (nil after `timeout`), so a stale clipboard never passes.
    static func copyBack(timeout: TimeInterval = 3, _ copy: () throws -> Void) rethrows -> String? {
        let sentinel = TextVerification.makeSentinel()
        setString(sentinel)
        let count = general.changeCount
        try copy()
        let changed = waitForChange(after: count, timeout: timeout) {
            if let text = string() { return text != sentinel }
            return false
        }
        return changed ? string() : nil
    }

    static func setImagePNG(_ png: Data) {
        general.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        general.writeObjects([item])
    }

    /// An image as macOS writes a screenshot copied to the clipboard: PNG and TIFF.
    static func setImage(png: Data, tiff: Data) {
        general.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        item.setData(tiff, forType: .tiff)
        general.writeObjects([item])
    }

    static func setFiles(_ urls: [URL]) {
        general.clearContents()
        general.writeObjects(urls as [NSURL])
    }

    static func fileURLs() -> [URL] {
        (general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

import AppKit
import CryptoKit
import Foundation

/// Text, image and file clipboard in both directions with the test VPS.
/// The remote side runs PowerShell helpers, loaded once through the text
/// clipboard, and answers through the text clipboard.
enum ClipboardCommand {
    struct CaseResult: Codable {
        var name: String
        var direction: String
        var verdict: Verdict
        var detail: String
    }

    struct Result: Codable {
        var cases: [CaseResult]
        var remoteFolder: String
    }

    /// One file in a manifest: relative path ('/' separators, NFC), SHA-256 hex and size.
    struct ManifestEntry: Codable, Equatable, Hashable {
        var path: String
        var sha256: String
        var size: Int64
    }

    static let imageWidth = 64
    static let imageHeight = 48

    /// Deterministic test pattern used on both sides.
    static func patternPixel(x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
        (UInt8((x * 4) % 256), UInt8((y * 5) % 256), UInt8(((x + y) * 3) % 256))
    }

    /// The test file set: relative path and size.
    static let fileSet: [(String, Int)] = [
        ("small-1KB.bin", 1024),
        ("large-50MB.bin", 50 * 1024 * 1024),
        ("folder/a.txt", 300),
        ("folder/nested/b.bin", 5000),
        ("Tiếng Việt – tệp thử.txt", 2048),
    ]

    static func run(_ args: Arguments) throws {
        try args.rejectUnknown(["skip-files", "app"])
        try OperatorConfirmation.require(machines: "the test VPS (test-vps)",
                                         actions: "type into the test VPS through the Run dialog and a PowerShell agent confined to windows it opens, and copy text, images and files (up to 50 MB) through the clipboard into a temporary folder it deletes afterwards")
        let host = try TestHostContext.load()
        var secrets = SecretGuard()
        host.addSecrets(to: &secrets)
        let writer = args.reportWriter(secrets: secrets)
        do {
            try Preflight.requireGUI(needsCapture: false)
        } catch let pending as PendingUser {
            struct Empty: Encodable {}
            try writer.write(subcommand: "clipboard", verdict: .pendingUser, summary: pending.description, mode: "GUI", notes: [],
                             result: Empty(), markdownBody: "Rerun `scripts/e2e-clipboard.sh` once fixed.\n")
            return
        }
        Caffeinate.start()
        Pasteboard.saveAndRestoreOnExit()

        let local = FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-e2e-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        Cleanup.shared.add("remove local clipboard test files") { try? FileManager.default.removeItem(at: local) }

        let appURL = args.string("app").map { URL(fileURLWithPath: $0) } ?? RemoteMacAppDriver.defaultAppURL()
        let session = AgentSession(appURL: appURL, frame: LatencyCommand.windowFrame())
        var cases: [CaseResult] = []
        var notes: [String] = []
        var abortReason: String?
        do {
            try session.start(host)
            notes.append(session.foregroundNote)
            guard let pid = session.pid else { throw HarnessError("RemoteMac is not running") }
            let agent = session.agent
            cases.append(try textMacToWin(agent))
            cases.append(try textWinToMac(agent))
            cases.append(try imageMacToWin(agent))
            cases.append(try screenshotMacToWin(agent))
            cases.append(try imageWinToMac(agent))
            if !args.flag("skip-files") {
                cases.append(try filesMacToWin(agent, local: local))
                cases += try filesWinToMac(agent, local: local, appPID: pid)
            }
        } catch {
            guard let reason = SafetyStop.reason(error) else {
                session.finish()
                throw error
            }
            abortReason = reason
            notes.append(reason)
        }
        // The agent deletes its desktop folder (Desktop\\rm-e2e-<nonce>) and temp files when it quits.
        session.finish()

        var verdicts = cases.map(\.verdict)
        if abortReason != nil { verdicts.append(.partial) }
        let verdict = Verdict.combine(verdicts)
        let result = Result(cases: cases, remoteFolder: "Desktop\\rm-e2e-<nonce> (deleted by the agent after the run)")
        var body = Markdown.table(["Case", "Direction", "Verdict", "Detail"], cases.map { [$0.name, $0.direction, $0.verdict.rawValue, $0.detail] })
        body += "Files: 1 KB, 50 MB, a folder with two nested files, and a Vietnamese file name; compared by SHA-256. Images: a \(imageWidth)×\(imageHeight) pattern compared pixel by pixel with alpha ignored, and a \(shotWidth)×\(shotHeight) screenshot-sized image Mac→Win read through both the bitmap and the PNG path, each timed against \(shotLimitMs) ms. The remote side is the harness's hidden agent; nothing is typed on the remote.\n"
        let summary = abortReason ?? cases.map { "\($0.name) \($0.direction): \($0.verdict.rawValue)" }.joined(separator: ", ")
        try writer.write(subcommand: "clipboard", verdict: verdict, summary: summary, mode: "GUI (RemoteMac.app, agent on the test VPS)",
                         notes: notes, result: result, markdownBody: body)
    }

    /// Waits for the Mac pasteboard to change after `count` with text that satisfies `accept`.
    static func waitForText(after count: Int, timeout: TimeInterval, accept: (String) -> Bool) -> String? {
        var reply: String?
        _ = Pasteboard.waitForChange(after: count, timeout: timeout) {
            guard let text = Pasteboard.string(), accept(text) else { return false }
            reply = text
            return true
        }
        return reply
    }

    // MARK: Text

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func textMacToWin(_ agent: RemoteAgent) throws -> CaseResult {
        let payload = "Mac→Win \(UUID().uuidString.prefix(8)) Tiếng Việt có dấu ✓ 😀".precomposedStringWithCanonicalMapping
        let id = agent.fire("arm-text")
        guard agent.awaitReply(id: id, prefix: "armed", timeout: 15) != nil else { throw AgentUnreachable(description: "arm-text") }
        Pasteboard.setString(payload)
        let reply = agent.awaitReply(id: id, prefix: "hash:", timeout: 15)
        let expected = "hash:" + sha256Hex(Data(payload.utf8))
        guard let reply else { return CaseResult(name: "text", direction: "Mac→Win", verdict: .fail, detail: "the remote saw no text") }
        return CaseResult(name: "text", direction: "Mac→Win", verdict: reply == expected ? .pass : .fail,
                          detail: reply == expected ? "SHA-256 of the remote text matches" : "the remote text hash differs")
    }

    private static func textWinToMac(_ agent: RemoteAgent) throws -> CaseResult {
        let expected = "Win→Mac \(UUID().uuidString.prefix(8)) Tiếng Việt có dấu ✓ 😀".precomposedStringWithCanonicalMapping
        let codes = expected.unicodeScalars.map { String($0.value) }.joined(separator: ",")
        agent.fire("set-text \(codes)")
        let count = Pasteboard.general.changeCount
        guard let reply = waitForText(after: count, timeout: 15, accept: { $0.hasPrefix("Win→Mac") }) else {
            return CaseResult(name: "text", direction: "Win→Mac", verdict: .fail, detail: "no text arrived")
        }
        let ok = TextVerification.matches(expected: expected, actual: reply)
        return CaseResult(name: "text", direction: "Win→Mac", verdict: ok ? .pass : .fail,
                          detail: ok ? "NFC match" : TextVerification.firstDifference(expected: expected, actual: reply).map {
                              "mismatch at scalar \($0.scalarIndex)"
                          } ?? "mismatch")
    }

    // MARK: Images

    /// A screenshot-sized image (2560×1080) of flat 40-pixel blocks, so it compresses like a real
    /// screenshot. Written as PNG and TIFF, as macOS writes a screenshot copied to the clipboard.
    static let shotWidth = 2560
    static let shotHeight = 1080
    /// Each path (bitmap for Paint/WordPad, PNG for browsers/Office) must deliver within this.
    static let shotLimitMs = 5000

    static func shotPixel(x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
        let bx = x / 40, by = y / 40
        return (UInt8((bx * 37) % 256), UInt8((by * 53) % 256), UInt8(((bx + by) * 29) % 256))
    }

    static func shotImage() -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: shotWidth, pixelsHigh: shotHeight, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: shotWidth * 4, bitsPerPixel: 32), let data = rep.bitmapData else { return nil }
        for y in 0..<shotHeight {
            for x in 0..<shotWidth {
                let (r, g, b) = shotPixel(x: x, y: y)
                let i = (y * shotWidth + x) * 4
                data[i] = r; data[i + 1] = g; data[i + 2] = b; data[i + 3] = 255
            }
        }
        return rep
    }

    /// Mac→Windows with a screenshot-sized image: the remote reads it once through the bitmap
    /// path (Clipboard.GetImage, what Paint and WordPad use) and once as the registered "PNG"
    /// format (what browsers and Office read), timing each and checking a pixel in every block.
    private static func screenshotMacToWin(_ agent: RemoteAgent) throws -> CaseResult {
        let name = "screenshot \(shotWidth)×\(shotHeight)"
        guard let rep = shotImage(), let png = rep.representation(using: .png, properties: [:]), let tiff = rep.tiffRepresentation else {
            throw HarnessError("Could not encode the screenshot-sized test image")
        }
        let id = agent.fire("arm-shot")
        guard agent.awaitReply(id: id, prefix: "armed", timeout: 15) != nil else { throw AgentUnreachable(description: "arm-shot") }
        Pasteboard.setImage(png: png, tiff: tiff)
        guard let reply = agent.awaitReply(id: id, prefix: "shot:", timeout: 90) else {
            return CaseResult(name: name, direction: "Mac→Win", verdict: .fail, detail: "the remote saw no image within 90 s")
        }
        let fields = reply.split(separator: ":").map(String.init)
        guard fields.count == 7, fields[1] == "\(shotWidth)x\(shotHeight)",
              let bitmapMs = Int(fields[2]), let bitmapBad = Int(fields[3]),
              let pngBytes = Int(fields[4]), let pngMs = Int(fields[5]), let pngBad = Int(fields[6]) else {
            return CaseResult(name: name, direction: "Mac→Win", verdict: .fail,
                              detail: "the remote saw no image or a different size (\(fields.dropFirst().first ?? "none"))")
        }
        let detail = "bitmap path \(bitmapMs) ms, \(bitmapBad) bad blocks; PNG path "
            + (pngBytes < 0 ? "not offered" : "\(pngBytes) bytes in \(pngMs) ms, \(pngBad) bad blocks")
            + " (Mac PNG \(png.count) bytes; limit \(shotLimitMs) ms per path)"
        let pass = bitmapBad == 0 && bitmapMs <= shotLimitMs && pngBytes > 0 && pngBad == 0 && pngMs <= shotLimitMs
        return CaseResult(name: name, direction: "Mac→Win", verdict: pass ? .pass : .fail, detail: detail)
    }

    static func patternPNG() -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: imageWidth, pixelsHigh: imageHeight, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: imageWidth * 4, bitsPerPixel: 32), let data = rep.bitmapData else { return nil }
        for y in 0..<imageHeight {
            for x in 0..<imageWidth {
                let (r, g, b) = patternPixel(x: x, y: y)
                let i = (y * imageWidth + x) * 4
                data[i] = r; data[i + 1] = g; data[i + 2] = b; data[i + 3] = 255
            }
        }
        return rep.representation(using: .png, properties: [:])
    }

    /// Mismatched pixel count and largest channel difference against the pattern.
    static func comparePattern(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> (mismatches: Int, maxDelta: Int) {
        var mismatches = 0
        var maxDelta = 0
        for y in 0..<height {
            for x in 0..<width {
                let actual = pixel(x, y)
                let expected = patternPixel(x: x, y: y)
                let delta = max(abs(Int(actual.0) - Int(expected.0)), abs(Int(actual.1) - Int(expected.1)), abs(Int(actual.2) - Int(expected.2)))
                if delta > 0 { mismatches += 1 }
                maxDelta = max(maxDelta, delta)
            }
        }
        return (mismatches, maxDelta)
    }

    private static func imageVerdict(_ result: (mismatches: Int, maxDelta: Int), direction: String) -> CaseResult {
        CaseResult(name: "image", direction: direction, verdict: result.mismatches == 0 ? .pass : .fail,
                   detail: result.mismatches == 0 ? "\(imageWidth)×\(imageHeight) pixels identical"
                       : "\(result.mismatches) pixels differ (max channel delta \(result.maxDelta))")
    }

    private static func imageMacToWin(_ agent: RemoteAgent) throws -> CaseResult {
        guard let png = patternPNG() else { throw HarnessError("Could not encode the test image") }
        let id = agent.fire("arm-image")
        guard agent.awaitReply(id: id, prefix: "armed", timeout: 15) != nil else { throw AgentUnreachable(description: "arm-image") }
        Pasteboard.setImagePNG(png)
        guard let reply = agent.awaitReply(id: id, prefix: "image:", timeout: 30) else {
            return CaseResult(name: "image", direction: "Mac→Win", verdict: .fail, detail: "the remote saw no image")
        }
        let parts = reply.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[1] == "\(imageWidth)x\(imageHeight)", let bytes = Data(base64Encoded: parts[2]),
              bytes.count == imageWidth * imageHeight * 3 else {
            return CaseResult(name: "image", direction: "Mac→Win", verdict: .fail, detail: "the remote saw no image or a different size (\(parts.dropFirst().first ?? "none"))")
        }
        let raw = [UInt8](bytes)
        return imageVerdict(comparePattern(width: imageWidth, height: imageHeight) { x, y in
            let i = (y * imageWidth + x) * 3
            return (raw[i], raw[i + 1], raw[i + 2])
        }, direction: "Mac→Win")
    }

    private static func imageWinToMac(_ agent: RemoteAgent) throws -> CaseResult {
        agent.fire("set-image \(imageWidth) \(imageHeight)")
        let count = Pasteboard.general.changeCount
        var rep: NSBitmapImageRep?
        _ = Pasteboard.waitForChange(after: count, timeout: 20) {
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                if let data = Pasteboard.general.data(forType: type), let image = NSBitmapImageRep(data: data) {
                    rep = image
                    return true
                }
            }
            return false
        }
        guard let rep else { return CaseResult(name: "image", direction: "Win→Mac", verdict: .fail, detail: "no image arrived") }
        guard rep.pixelsWide == imageWidth, rep.pixelsHigh == imageHeight, rep.bitsPerSample == 8, rep.samplesPerPixel >= 3 else {
            return CaseResult(name: "image", direction: "Win→Mac", verdict: .fail,
                              detail: "unexpected image \(rep.pixelsWide)×\(rep.pixelsHigh), \(rep.bitsPerSample) bits, \(rep.samplesPerPixel) samples")
        }
        let alphaFirst = rep.hasAlpha && rep.bitmapFormat.contains(.alphaFirst)
        let offset = alphaFirst ? 1 : 0
        var samples = [Int](repeating: 0, count: rep.samplesPerPixel)
        return imageVerdict(comparePattern(width: imageWidth, height: imageHeight) { x, y in
            rep.getPixel(&samples, atX: x, y: y)
            return (UInt8(samples[offset]), UInt8(samples[offset + 1]), UInt8(samples[offset + 2]))
        }, direction: "Win→Mac")
    }

    // MARK: Files

    /// Writes the file set with random contents under `root`; returns the top-level items.
    static func makeLocalFiles(at root: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder/nested"), withIntermediateDirectories: true)
        for (path, size) in fileSet {
            var bytes = [UInt8](repeating: 0, count: size)
            guard SecRandomCopyBytes(kSecRandomDefault, size, &bytes) == errSecSuccess else { throw HarnessError("No random bytes") }
            try Data(bytes).write(to: root.appendingPathComponent(path.precomposedStringWithCanonicalMapping))
        }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    }

    /// Relative path, SHA-256 and size of every regular file under `root`.
    static func manifest(of root: URL) throws -> Set<ManifestEntry> {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var entries = Set<ManifestEntry>()
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let full = url.resolvingSymlinksInPath().standardizedFileURL.path
            let relative = String(full.dropFirst(base.count + 1)).precomposedStringWithCanonicalMapping
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            entries.insert(ManifestEntry(path: relative, sha256: sha256Hex(data), size: Int64(data.count)))
        }
        return entries
    }

    static func parseManifest(_ reply: String) -> Set<ManifestEntry>? {
        guard reply.hasPrefix("manifest:"), let data = reply.dropFirst("manifest:".count).data(using: .utf8),
              let entries = try? JSONDecoder().decode([ManifestEntry].self, from: data) else { return nil }
        return Set(entries.map { ManifestEntry(path: $0.path.precomposedStringWithCanonicalMapping, sha256: $0.sha256.lowercased(), size: $0.size) })
    }

    static func describeManifestDifference(expected: Set<ManifestEntry>, actual: Set<ManifestEntry>) -> String {
        if expected == actual { return "\(expected.count) files, all SHA-256 identical" }
        let missing = expected.subtracting(actual).map(\.path).sorted()
        let extra = actual.subtracting(expected).map(\.path).sorted()
        return "missing or different: \(missing.joined(separator: ", ")); unexpected: \(extra.joined(separator: ", "))"
    }

    private static func filesMacToWin(_ agent: RemoteAgent, local: URL) throws -> CaseResult {
        let source = local.appendingPathComponent("m2w-src", isDirectory: true)
        let items = try makeLocalFiles(at: source)
        let expected = try manifest(of: source)
        let id = agent.fire("arm-files \(fileSet.count)")
        guard agent.awaitReply(id: id, prefix: "armed", timeout: 15) != nil else { throw AgentUnreachable(description: "arm-files") }
        Pasteboard.setFiles(items)
        guard let reply = agent.awaitReply(id: id, prefix: "manifest:", timeout: 900), let actual = parseManifest(reply) else {
            return CaseResult(name: "files", direction: "Mac→Win", verdict: .fail, detail: "no manifest came back from the remote")
        }
        return CaseResult(name: "files", direction: "Mac→Win", verdict: actual == expected ? .pass : .fail,
                          detail: describeManifestDifference(expected: expected, actual: actual))
    }

    private static func filesWinToMac(_ agent: RemoteAgent, local: URL, appPID: pid_t) throws -> [CaseResult] {
        let seed = Int.random(in: 1...1_000_000)
        guard let reply = try? agent.call("make-files \(seed)", timeout: 180), let expected = parseManifest(reply) else {
            return [CaseResult(name: "files", direction: "Win→Mac", verdict: .fail, detail: "the remote did not create the test files")]
        }
        agent.fire("copy-files")
        let count = Pasteboard.general.changeCount
        guard Pasteboard.waitForChange(after: count, timeout: 30, accept: { !Pasteboard.fileURLs().isEmpty }) else {
            return [CaseResult(name: "files", direction: "Win→Mac", verdict: .fail, detail: "no file URLs arrived on the pasteboard")]
        }
        let urls = Pasteboard.fileURLs()

        // 1. NSFileCoordinator reads, the same trigger Finder uses, off the main thread.
        let coordinated = local.appendingPathComponent("w2m-coordinated", isDirectory: true)
        try FileManager.default.createDirectory(at: coordinated, withIntermediateDirectories: true)
        var copyError: String?
        let done = DispatchSemaphoreBox()
        DispatchQueue.global(qos: .userInitiated).async {
            for url in urls {
                var coordinationError: NSError?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { actual in
                    do {
                        try FileManager.default.copyItem(at: actual, to: coordinated.appendingPathComponent(actual.lastPathComponent))
                    } catch {
                        copyError = "copy failed: \(error.localizedDescription)"
                    }
                }
                if let coordinationError { copyError = "coordination failed: \(coordinationError.localizedDescription)" }
            }
            done.signal()
        }
        var results: [CaseResult] = []
        if spin(900, until: { done.isSignalled }) {
            let actual = try manifest(of: coordinated)
            results.append(CaseResult(name: "files (NSFileCoordinator)", direction: "Win→Mac",
                                      verdict: copyError == nil && actual == expected ? .pass : .fail,
                                      detail: copyError ?? describeManifestDifference(expected: expected, actual: actual)))
        } else {
            results.append(CaseResult(name: "files (NSFileCoordinator)", direction: "Win→Mac", verdict: .fail, detail: "timed out after 900 s"))
        }

        // 2. One real Finder ⌘V into a temp folder.
        results.append(try finderPaste(into: local.appendingPathComponent("w2m-finder", isDirectory: true), expected: expected, appPID: appPID))
        return results
    }

    private static func finderPaste(into folder: URL, expected: Set<ManifestEntry>, appPID: pid_t) throws -> CaseResult {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            return CaseResult(name: "files (Finder ⌘V)", direction: "Win→Mac", verdict: .fail, detail: "Finder is not running")
        }
        let finderPID = finder.processIdentifier
        var window: AXUIElement?
        spin(10) {
            window = AX.windows(of: finderPID).first { AX.title($0) == folder.lastPathComponent }
            return window != nil
        }
        defer {
            if let window { _ = AX.close(window) }
            Frontmost.activate(appPID)
        }
        guard let window, Frontmost.activate(finderPID) else {
            return CaseResult(name: "files (Finder ⌘V)", direction: "Win→Mac", verdict: .fail, detail: "the Finder window did not open")
        }
        AX.raise(window)
        spin(0.8)
        // Final focus check right before the keystroke: if RemoteMac (or anything else) is
        // frontmost, ⌘V would reach it, and RemoteMac would send Ctrl+V to the remote.
        guard Frontmost.pid() == finderPID else {
            return CaseResult(name: "files (Finder ⌘V)", direction: "Win→Mac", verdict: .fail,
                              detail: "Finder was not frontmost right before ⌘V; nothing was pressed")
        }
        KeyInjector.press(VirtualKey.v, modifiers: .command)
        var actual = Set<ManifestEntry>()
        var lastSize: Int64 = -1
        var stableSince = Date()
        let complete = spin(900) {
            guard let current = try? manifest(of: folder) else { return false }
            let size = current.reduce(0) { $0 + $1.size }
            if size != lastSize {
                lastSize = size
                stableSince = Date()
            }
            actual = current
            return current.count >= expected.count && Date().timeIntervalSince(stableSince) > 3
        }
        return CaseResult(name: "files (Finder ⌘V)", direction: "Win→Mac", verdict: complete && actual == expected ? .pass : .fail,
                          detail: complete ? describeManifestDifference(expected: expected, actual: actual) : "timed out after 900 s")
    }
}

/// A completion flag readable from the main thread while it spins.
final class DispatchSemaphoreBox {
    private let lock = NSLock()
    private var flag = false
    func signal() { lock.lock(); flag = true; lock.unlock() }
    var isSignalled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

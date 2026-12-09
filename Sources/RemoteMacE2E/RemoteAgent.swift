import AppKit
import Foundation
import RDPSession

/// A keystroke batch found a foreground window the harness did not launch: the whole run stops.
struct ForegroundMismatch: Error, CustomStringConvertible {
    var target: String
    var description: String {
        "ABORTED: the remote foreground window is not the harness's own \(target) window; no further input was sent"
    }
}

/// The agent did not answer (for example the client's clipboard is not syncing). Nothing is typed.
struct AgentUnreachable: Error, CustomStringConvertible {
    var description: String
}

/// What the Mac pasteboard showed while the harness waited for the agent's ready reply:
/// categories only, never contents (the remote clipboard may hold someone else's data).
struct PasteboardWatch {
    let nonce: String
    private var lastCount: Int
    /// Pasteboard changes after the agent script was written.
    private(set) var changes = 0
    /// The latest contents offered text that could not be read.
    private(set) var unreadableText = false
    private(set) var lastKind = "none"

    init(nonce: String, baseline: Int) {
        self.nonce = nonce
        lastCount = baseline
    }

    mutating func observe(changeCount: Int, types: [NSPasteboard.PasteboardType], text: String?) {
        if changeCount != lastCount {
            lastCount = changeCount
            changes += 1
        }
        unreadableText = text == nil && types.contains(.string)
        lastKind = Self.kind(text, types: types, nonce: nonce)
    }

    static func kind(_ text: String?, types: [NSPasteboard.PasteboardType], nonce: String) -> String {
        guard let text else { return types.isEmpty ? "empty" : "no text (\(types.count) type(s))" }
        if text.hasPrefix("RMREPLY:\(nonce):") { return "a reply from this run's agent" }
        if text.hasPrefix("RMREPLY:") { return "a reply from another run's agent" }
        if text.hasPrefix(RemoteAgent.loaderMarker(nonce: nonce)) { return "this run's agent script" }
        if text.hasPrefix("#RMAGENT-") { return "another run's agent script" }
        return "other text, \(text.count) characters"
    }
}

extension String {
    fileprivate func ifEmpty(_ replacement: String) -> String { isEmpty ? replacement : self }
}

/// A hidden PowerShell agent in the test-VPS session, controlled through the clipboard.
///
/// Safety rules for a test VPS whose desktop may be in live use:
/// - It only runs whitelisted verbs from clipboard text prefixed `RMCMD:<nonce>:`.
/// - It launches its own targets (a uniquely named Notepad file, an isolated Edge profile, its
///   own console), each with a window title carrying the nonce, and closes only those.
/// - Before every keystroke batch the harness asks it whether the foreground window carries the
///   nonce of the intended target; a "no" aborts the whole run.
/// - It records a hash of the foreground window title at start and restores that window to the
///   foreground when it quits. It exits by itself after 20 idle minutes.
final class RemoteAgent {
    let nonce: String
    private var nextID = 1
    private(set) var originalForegroundHash: String?
    /// When the bootstrap pressed Return on the loader command (host clock seconds).
    private(set) var loaderStartedAt: Double?

    init() {
        nonce = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
    }

    // MARK: Bootstrap

    /// The first line of this run's agent script. The loader runs only clipboard text that
    /// starts with it, so it never runs text from an earlier run or anything else on the
    /// remote clipboard.
    static func loaderMarker(nonce: String) -> String { "#RMAGENT-\(nonce)" }

    /// Typed into the Run dialog by a short headless session: a hidden PowerShell that waits up
    /// to 3 minutes for this run's agent script to appear on the remote clipboard, then runs it.
    /// A prefix test, not `-like`: before PowerShell 5 the `*` wildcard stops at a line break, so
    /// the multi-line script never matched on Windows Server 2012 R2.
    static func loaderCommand(nonce: String) -> String {
        "powershell -NoP -STA -W Hidden -C \"Add-Type -A System.Windows.Forms;for($i=0;$i -lt 180;$i++){$t=[Windows.Forms.Clipboard]::GetText();if(([string]$t).StartsWith('\(loaderMarker(nonce: nonce))')){iex $t;break};sleep 1}\""
    }

    /// Starts this agent's loader through a headless RDPSession (clipboard off, nothing else
    /// typed), with the painted-desktop and Run-dialog pixel checks. The caller connects its
    /// client next.
    func startLoader(_ host: TestHostContext) throws {
        let probe = SessionProbe(label: "test-vps-bootstrap", configuration: testHostConfiguration(host), knownHosts: try temporaryKnownHosts())
        defer { probe.disconnectAndWait() }
        guard probe.connectAndWait(timeout: 45) else {
            throw HarnessError("The test VPS did not connect for the agent bootstrap: \(SessionProbe.describe(probe.state))")
        }
        guard RemoteKeys.run(Self.loaderCommand(nonce: nonce), on: probe) else {
            throw HarnessError("The Run dialog could not be confirmed on the test VPS; nothing was typed")
        }
        loaderStartedAt = HostClock.nowSeconds()
        spin(2)
        try HiddenCommand.requireConnected(probe, during: "the agent bootstrap")
    }

    /// Puts the agent script on the Mac pasteboard (the connected client syncs it to the remote)
    /// and waits for the agent's ready reply with the foreground-title hash. On failure the error
    /// names the last stage the clipboard exchange reached.
    func awaitReady(timeout: TimeInterval = 90) throws {
        let app = RemoteMacAppDriver.current
        app?.pollEvents()
        let eventMark = app?.events.count ?? 0
        let appLog = (app?.process?.processIdentifier).flatMap { AppClipboardLog.start(pid: $0) }
        defer { appLog?.stop() }
        Pasteboard.setString(script)
        let count = Pasteboard.general.changeCount
        let prefix = "RMREPLY:\(nonce):0:ready:"
        let fatal = "RMREPLY:\(nonce):0:fatal:"
        var watch = PasteboardWatch(nonce: nonce, baseline: count)
        var reply: String?
        _ = Pasteboard.waitForChange(after: count, timeout: timeout) {
            let text = Pasteboard.string()
            watch.observe(changeCount: Pasteboard.general.changeCount, types: Pasteboard.general.types ?? [], text: text)
            guard let text, text.hasPrefix(prefix) || text.hasPrefix(fatal) else { return false }
            reply = text
            return true
        }
        if let reply, reply.hasPrefix(fatal) {
            throw AgentUnreachable(description: "The remote agent stopped before its ready reply (\(reply.dropFirst(fatal.count).prefix(160)))")
        }
        guard let reply else {
            let stage = startStage(watch: watch, appLog: appLog) + "; " + (app?.stateNote(since: eventMark) ?? "RemoteMac was not launched")
            appLog?.lines.suffix(12).forEach { Log.info("RemoteMac clipboard: \($0)") }
            throw AgentUnreachable(description: "The remote agent did not start within \(Int(timeout)) s (\(stage))")
        }
        originalForegroundHash = String(reply.dropFirst(prefix.count))
        Log.info("agent ready (original foreground title hash \(originalForegroundHash ?? "-"))")
        Cleanup.shared.add("quit the remote agent") { [weak self] in _ = try? self?.call("quit", timeout: 20) }
    }

    /// The furthest stage the agent start reached, from the Mac pasteboard and RemoteMac's
    /// clipboard log. Categories, counts and sizes only, never clipboard contents.
    private func startStage(watch: PasteboardWatch, appLog: AppClipboardLog?) -> String {
        var facts: [String] = []
        if let loaderStartedAt {
            facts.append(String(format: "loader typed %.0f s earlier; it polls for about 180 s", HostClock.nowSeconds() - loaderStartedAt))
        }
        var log: AppClipboardLog.Summary?
        if let appLog, appLog.unavailableReason == nil {
            let s = appLog.summary()
            log = s
            facts.append("RemoteMac text announcements \(s.announcedText), server text requests \(s.textRequests), "
                         + "answers \(s.textAnswerBytes.map { "\($0) B" }.joined(separator: "/").ifEmpty("none")), "
                         + "failed answers \(s.textAnswerFailures)")
        } else {
            facts.append("RemoteMac clipboard log unavailable (\(appLog?.unavailableReason ?? "log stream did not start"))")
        }
        let stage: String
        if watch.changes > 0 {
            if watch.unreadableText {
                stage = "RemoteMac put remote clipboard text on the Mac pasteboard, but this process could not read it "
                    + "(pasteboard access: \(Pasteboard.accessBehaviorDescription))"
            } else {
                stage = "the Mac pasteboard changed \(watch.changes) time(s) after the script was written "
                    + "(last: \(watch.lastKind)), but no ready reply from this run's agent"
            }
        } else if let log {
            if log.announcedText == 0 {
                stage = "RemoteMac never announced the script to the server (clipboard channel not active or not ready)"
            } else if log.textRequests == 0 {
                stage = "RemoteMac announced the script, but nothing on the server asked for it: the loader is not "
                    + "polling the remote clipboard (never started, exited or was stopped), or the remote clipboard "
                    + "service does not serve this session"
            } else if log.textAnswerBytes.isEmpty {
                stage = "the server asked for the script, but RemoteMac answered with a failure"
            } else {
                stage = "the server fetched the script, but no reply came back: the agent failed before its ready "
                    + "reply, or the remote clipboard change never reached RemoteMac"
            }
        } else {
            stage = "no Mac pasteboard change after the script was written"
        }
        return ([stage] + facts).joined(separator: "; ")
    }

    // MARK: Commands

    /// Sends a command and returns the agent's reply text (after the `RMREPLY:<nonce>:<id>:` prefix).
    @discardableResult
    func call(_ command: String, timeout: TimeInterval = 15) throws -> String {
        let id = fire(command)
        guard let reply = awaitReply(id: id, timeout: timeout) else {
            throw AgentUnreachable(description: "The remote agent did not answer \(command.split(separator: " ").first ?? "")")
        }
        if reply.hasPrefix("error:") { throw HarnessError("Remote agent: \(command.split(separator: " ").first ?? "") failed (\(reply))") }
        return reply
    }

    /// Sends a command without waiting; returns its id.
    @discardableResult
    func fire(_ command: String) -> Int {
        let id = nextID
        nextID += 1
        Pasteboard.setString("RMCMD:\(nonce):\(id):\(command)")
        return id
    }

    /// Waits for a reply to `id` whose text starts with `prefix` (any text when empty).
    func awaitReply(id: Int, prefix: String = "", timeout: TimeInterval) -> String? {
        let head = "RMREPLY:\(nonce):\(id):"
        var reply: String?
        spin(timeout) {
            guard let text = Pasteboard.string(), text.hasPrefix(head) else { return false }
            let body = String(text.dropFirst(head.count))
            guard prefix.isEmpty || body.hasPrefix(prefix) || body.hasPrefix("error:") else { return false }
            reply = body
            return true
        }
        return reply
    }

    /// Before every keystroke batch: the foreground window must be this run's `target` window.
    func requireForeground(_ target: String) throws {
        let answer = try call("fg \(target)", timeout: 10)
        guard answer == "yes" else { throw ForegroundMismatch(target: target) }
    }

    /// Opens one of the agent's own targets and confirms it is in the foreground.
    func open(_ command: String, target: String, timeout: TimeInterval = 40) throws {
        let reply = try call(command, timeout: timeout)
        guard reply == "ok" else { throw ForegroundMismatch(target: target) }
        try requireForeground(target)
    }

    // MARK: Script

    var script: String { Self.template.replacingOccurrences(of: "__NONCE__", with: nonce) }

    /// The agent script runs hidden, so an uncaught error inside it (an Add-Type compile error,
    /// a cmdlet missing on PowerShell 4) is reported as `RMREPLY:<nonce>:0:fatal:<type>:line<n>:<error id>`
    /// instead of ending it silently; line 1 is the marker line. No message text, which can
    /// carry user paths.
    static let template = #"""
    #RMAGENT-__NONCE__
    $ErrorActionPreference = 'Stop'
    $N = '__NONCE__'
    trap { $f = "RMREPLY:${N}:0:fatal:" + $_.Exception.GetType().Name + ':line' + $_.InvocationInfo.ScriptLineNumber + ':' + $_.FullyQualifiedErrorId; try { [Windows.Forms.Clipboard]::SetText($f) } catch {}; break }
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    Add-Type -TypeDefinition @'
    using System;
    using System.Runtime.InteropServices;
    using System.Text;
    public static class RMWin {
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
        [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
        [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
        delegate bool EnumProc(IntPtr h, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
        public static string Title(IntPtr h) { var s = new StringBuilder(1024); GetWindowText(h, s, 1024); return s.ToString(); }
        public static IntPtr Find(string part) {
            IntPtr found = IntPtr.Zero;
            EnumWindows(delegate (IntPtr h, IntPtr l) { if (IsWindowVisible(h) && Title(h).Contains(part)) { found = h; return false; } return true; }, IntPtr.Zero);
            return found;
        }
        public static bool ForegroundHas(string part) { return Title(GetForegroundWindow()).Contains(part); }
        public static bool Focus(IntPtr h) {
            IntPtr fg = GetForegroundWindow();
            uint pid;
            uint fgThread = GetWindowThreadProcessId(fg, out pid);
            uint me = GetCurrentThreadId();
            bool attached = fgThread != 0 && fgThread != me && AttachThreadInput(me, fgThread, true);
            BringWindowToTop(h);
            bool ok = SetForegroundWindow(h);
            if (attached) AttachThreadInput(me, fgThread, false);
            return ok;
        }
        public static void CtrlKey(byte vk) {
            keybd_event(0x11, 0, 0, UIntPtr.Zero); keybd_event(vk, 0, 0, UIntPtr.Zero);
            keybd_event(vk, 0, 2, UIntPtr.Zero); keybd_event(0x11, 0, 2, UIntPtr.Zero);
        }
    }
    '@
    function Sha([byte[]]$b) { ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($b))).Replace('-', '').ToLower() }
    $script:OrigFg = [RMWin]::GetForegroundWindow()
    $script:OrigHash = (Sha ([Text.Encoding]::UTF8.GetBytes([RMWin]::Title($script:OrigFg)))).Substring(0, 12)
    $script:T = @{}
    $script:ConsolePid = $null
    $script:Armed = $null
    $script:Own = 0
    $script:Desk = Join-Path ([Environment]::GetFolderPath('Desktop')) "rm-e2e-$N"
    $script:Tmp = Join-Path $env:TEMP "rm-e2e-$N"
    New-Item -ItemType Directory -Force -Path $script:Tmp | Out-Null
    function Marker([string]$name) { "rm-e2e-$N-$name" }
    function Clip([scriptblock]$action) { for ($i = 0; $i -lt 20; $i++) { try { & $action; $script:Own = [RMWin]::GetClipboardSequenceNumber(); return } catch { Start-Sleep -Milliseconds 100 } } }
    function Reply([string]$id, [string]$s) { $text = "RMREPLY:${N}:${id}:" + $s; Clip { [Windows.Forms.Clipboard]::SetText($text) } }
    function Wait-Window([string]$part, [int]$seconds) { for ($i = 0; $i -lt $seconds * 5; $i++) { $h = [RMWin]::Find($part); if ($h -ne [IntPtr]::Zero) { return $h }; Start-Sleep -Milliseconds 200 }; return [IntPtr]::Zero }
    function Show-Target([string]$name, [IntPtr]$h, [bool]$max) {
        if ($h -eq [IntPtr]::Zero) { return 'error:no-window' }
        $script:T[$name] = $h
        if ($max) { [void][RMWin]::ShowWindow($h, 3) }
        [void][RMWin]::Focus($h); Start-Sleep -Milliseconds 500
        if ([RMWin]::ForegroundHas((Marker $name))) { 'ok' } else { 'nofocus' }
    }
    function Open-Notepad([string]$tag, [int]$lines) {
        $f = Join-Path $script:Tmp ((Marker 'notepad') + "-$tag.txt")
        if ($lines -gt 0) { [IO.File]::WriteAllLines($f, [string[]](1..$lines | ForEach-Object { '{0:000} scrolling test line' -f $_ })) } else { [IO.File]::WriteAllText($f, '') }
        Start-Process notepad.exe -ArgumentList ('"' + $f + '"')
        Show-Target 'notepad' (Wait-Window (Marker 'notepad') 20) $true
    }
    function Close-Notepad {
        $h = $script:T['notepad']
        if (-not $h -or -not [RMWin]::IsWindow($h)) { $script:T.Remove('notepad'); return 'none' }
        [void][RMWin]::Focus($h); Start-Sleep -Milliseconds 400
        if (-not [RMWin]::ForegroundHas((Marker 'notepad'))) { return 'error:not-foreground' }
        [RMWin]::CtrlKey(0x53); Start-Sleep -Milliseconds 800
        if (-not [RMWin]::ForegroundHas((Marker 'notepad'))) { return 'error:not-foreground' }
        [RMWin]::CtrlKey(0x57); Start-Sleep -Milliseconds 800
        $script:T.Remove('notepad'); 'ok'
    }
    function Open-Edge {
        $dir = Join-Path $script:Tmp 'edge'
        $url = 'data:text/html,<title>' + (Marker 'edge') + '</title><textarea%20autofocus%20cols=90%20rows=8></textarea>'
        Start-Process msedge.exe -ArgumentList @(('--user-data-dir="' + $dir + '"'), '--no-first-run', '--no-default-browser-check', '--new-window', ('"' + $url + '"'))
        Show-Target 'edge' (Wait-Window (Marker 'edge') 30) $false
    }
    function Close-Edge {
        $dir = Join-Path $script:Tmp 'edge'
        Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($dir) } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        $script:T.Remove('edge'); 'ok'
    }
    function Open-Console {
        $s = "`$host.UI.RawUI.WindowTitle = '" + (Marker 'console') + "'; `$a = Read-Host; `$b = Read-Host; Add-Type -A System.Windows.Forms; [Windows.Forms.Clipboard]::SetText('RMRH:${N}:' + `$a + [char]10 + `$b)"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($s))
        $p = Start-Process powershell.exe -PassThru -ArgumentList @('-NoLogo', '-NoProfile', '-STA', '-EncodedCommand', $enc)
        $script:ConsolePid = $p.Id
        Show-Target 'console' (Wait-Window (Marker 'console') 20) $false
    }
    function Close-Console { if ($script:ConsolePid) { Stop-Process -Id $script:ConsolePid -Force -ErrorAction SilentlyContinue; $script:ConsolePid = $null }; $script:T.Remove('console'); 'ok' }
    function Start-Workload([int]$seconds) {
        $s = "`$host.UI.RawUI.WindowTitle = '" + (Marker 'workload') + "'; `$e = (Get-Date).AddSeconds($seconds); while ((Get-Date) -lt `$e) { Get-Random; Start-Sleep -Milliseconds 15 }"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($s))
        Start-Process powershell.exe -ArgumentList @('-NoLogo', '-NoProfile', '-EncodedCommand', $enc) | Out-Null
        'ok'
    }
    function Hash-Text([string]$t) { $t = $t.Replace("`r`n", "`n").TrimEnd("`r", "`n").Normalize([Text.NormalizationForm]::FormC); Sha ([Text.Encoding]::UTF8.GetBytes($t)) }
    function Image-Text {
        $i = [Windows.Forms.Clipboard]::GetImage(); if ($null -eq $i) { return 'image:none' }
        $bm = New-Object Drawing.Bitmap $i; $w = $bm.Width; $h = $bm.Height; $buf = New-Object byte[] ($w * $h * 3); $k = 0
        for ($y = 0; $y -lt $h; $y++) { for ($x = 0; $x -lt $w; $x++) { $p = $bm.GetPixel($x, $y); $buf[$k] = $p.R; $buf[$k + 1] = $p.G; $buf[$k + 2] = $p.B; $k += 3 } }
        "image:${w}x${h}:" + [Convert]::ToBase64String($buf)
    }
    function Shot-Check($bm) {
        $bad = 0
        for ($y = 20; $y -lt $bm.Height; $y += 40) { for ($x = 20; $x -lt $bm.Width; $x += 40) {
            $p = $bm.GetPixel($x, $y); $bx = [int][Math]::Floor($x / 40); $by = [int][Math]::Floor($y / 40)
            if ([Math]::Abs($p.R - (($bx * 37) % 256)) -gt 2 -or [Math]::Abs($p.G - (($by * 53) % 256)) -gt 2 -or [Math]::Abs($p.B - ((($bx + $by) * 29) % 256)) -gt 2) { $bad++ }
        } }
        $bad
    }
    function Shot-Text {
        $sw = [Diagnostics.Stopwatch]::StartNew(); $i = [Windows.Forms.Clipboard]::GetImage(); $bmpMs = $sw.ElapsedMilliseconds
        if ($null -eq $i) { return 'shot:none' }
        $bad = Shot-Check (New-Object Drawing.Bitmap $i)
        $sw.Restart(); $s = [Windows.Forms.Clipboard]::GetData('PNG'); $pngMs = $sw.ElapsedMilliseconds
        $pngBytes = -1; $pngBad = -1
        if ($s -is [IO.Stream]) { $pngBytes = $s.Length; $pngBad = Shot-Check (New-Object Drawing.Bitmap $s) }
        "shot:$($i.Width)x$($i.Height):${bmpMs}:${bad}:${pngBytes}:${pngMs}:${pngBad}"
    }
    function Set-Pattern([int]$w, [int]$h) {
        $bm = New-Object Drawing.Bitmap $w, $h
        for ($y = 0; $y -lt $h; $y++) { for ($x = 0; $x -lt $w; $x++) { $bm.SetPixel($x, $y, [Drawing.Color]::FromArgb(255, ($x * 4) % 256, ($y * 5) % 256, (($x + $y) * 3) % 256)) } }
        Clip { [Windows.Forms.Clipboard]::SetImage($bm) }
    }
    function Manifest([string]$root) {
        $items = @(Get-ChildItem -LiteralPath $root -Recurse -File | ForEach-Object { [pscustomobject]@{ path = $_.FullName.Substring($root.Length + 1).Replace('\', '/').Normalize([Text.NormalizationForm]::FormC); sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower(); size = $_.Length } })
        'manifest:' + (ConvertTo-Json -InputObject $items -Compress)
    }
    function Paste-Files([int]$expect) {
        $d = Join-Path $script:Desk 'm2w'; New-Item -ItemType Directory -Force -Path $d | Out-Null
        if ([Windows.Forms.Clipboard]::ContainsFileDropList()) { foreach ($p in [Windows.Forms.Clipboard]::GetFileDropList()) { Copy-Item -LiteralPath $p -Destination $d -Recurse -Force } }
        else { (New-Object -ComObject Shell.Application).Namespace($d).Self.InvokeVerb('Paste') }
        $last = ''; $stable = 0
        for ($i = 0; $i -lt 900 -and $stable -lt 3; $i++) { Start-Sleep 1; $s = Get-ChildItem -LiteralPath $d -Recurse -File | Measure-Object Length -Sum; $cur = "$($s.Count):$($s.Sum)"; if ($s.Count -ge $expect -and $cur -eq $last) { $stable++ } else { $stable = 0 }; $last = $cur }
        Manifest $d
    }
    function Make-Files([int]$seed) {
        $d = Join-Path $script:Desk 'w2m'; New-Item -ItemType Directory -Force -Path (Join-Path $d 'folder\nested') | Out-Null
        $r = New-Object Random $seed
        foreach ($f in @(@('small-1KB.bin', 1024), @('large-50MB.bin', 52428800), @('folder\a.txt', 300), @('folder\nested\b.bin', 5000), @('Tiếng Việt – tệp thử.txt', 2048))) { $b = New-Object byte[] $f[1]; $r.NextBytes($b); [IO.File]::WriteAllBytes((Join-Path $d $f[0]), $b) }
        Manifest $d
    }
    function Copy-Files {
        $col = New-Object System.Collections.Specialized.StringCollection
        Get-ChildItem -LiteralPath (Join-Path $script:Desk 'w2m') | ForEach-Object { [void]$col.Add($_.FullName) }
        Clip { [Windows.Forms.Clipboard]::SetFileDropList($col) }
    }
    function Cleanup-All {
        [void](Close-Console); [void](Close-Edge); if ($script:T['notepad']) { [void](Close-Notepad) }
        Start-Sleep -Milliseconds 800
        Remove-Item -LiteralPath $script:Desk -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue
        if ([RMWin]::IsWindow($script:OrigFg)) { [void][RMWin]::Focus($script:OrigFg) }
    }
    function Dispatch([string]$id, [string[]]$w) {
        switch ($w[0]) {
            'ping' { 'pong' }
            'fg' { if ([RMWin]::ForegroundHas((Marker $w[1]))) { 'yes' } else { 'no' } }
            'focus' { $h = $script:T[$w[1]]; if ($h) { [void][RMWin]::Focus($h); Start-Sleep -Milliseconds 400 }; if ([RMWin]::ForegroundHas((Marker $w[1]))) { 'yes' } else { 'no' } }
            'open-notepad' { Open-Notepad $w[1] ([int]$w[2]) }
            'close-notepad' { Close-Notepad }
            'open-edge' { Open-Edge }
            'close-edge' { Close-Edge }
            'open-console' { Open-Console }
            'close-console' { Close-Console }
            'workload' { Start-Workload ([int]$w[1]) }
            'arm-text' { $script:Armed = @{ kind = 'text'; id = $id }; 'armed' }
            'arm-image' { $script:Armed = @{ kind = 'image'; id = $id }; 'armed' }
            'arm-shot' { $script:Armed = @{ kind = 'shot'; id = $id }; 'armed' }
            'arm-files' { $script:Armed = @{ kind = 'files'; id = $id; n = [int]$w[1] }; 'armed' }
            'set-text' { $t = -join ($w[1].Split(',') | ForEach-Object { [char]::ConvertFromUtf32([int]$_) }); Clip { [Windows.Forms.Clipboard]::SetText($t) }; $null }
            'set-image' { Set-Pattern ([int]$w[1]) ([int]$w[2]); $null }
            'make-files' { Make-Files ([int]$w[1]) }
            'copy-files' { Copy-Files; $null }
            'quit' { Cleanup-All; 'bye' }
            default { 'error:unknown-verb' }
        }
    }
    Reply '0' ('ready:' + $script:OrigHash)
    $last = [RMWin]::GetClipboardSequenceNumber()
    $idle = Get-Date
    $running = $true
    $prefix = "RMCMD:${N}:"
    while ($running) {
        Start-Sleep -Milliseconds 150
        if (((Get-Date) - $idle).TotalMinutes -ge 20) { Cleanup-All; break }
        $seq = [RMWin]::GetClipboardSequenceNumber()
        if ($seq -eq $last) { continue }
        $last = $seq
        if ($seq -eq $script:Own) { continue }
        $cmdId = $null
        try {
            $a = $script:Armed
            if ($a -and $a.kind -eq 'image' -and [Windows.Forms.Clipboard]::ContainsImage()) { $script:Armed = $null; Reply $a.id (Image-Text); continue }
            if ($a -and $a.kind -eq 'shot' -and [Windows.Forms.Clipboard]::ContainsImage()) { $script:Armed = $null; Reply $a.id (Shot-Text); continue }
            if ($a -and $a.kind -eq 'files' -and ([Windows.Forms.Clipboard]::ContainsFileDropList() -or [Windows.Forms.Clipboard]::ContainsData('FileGroupDescriptorW'))) { $script:Armed = $null; Reply $a.id (Paste-Files $a.n); continue }
            if (-not [Windows.Forms.Clipboard]::ContainsText()) { continue }
            $t = $null
            for ($i = 0; $i -lt 10 -and $null -eq $t; $i++) { try { $t = [Windows.Forms.Clipboard]::GetText() } catch { Start-Sleep -Milliseconds 100 } }
            if ($null -eq $t) { continue }
            if ($t.StartsWith($prefix)) {
                $idle = Get-Date
                $parts = $t.Substring($prefix.Length).Split([char[]]@([char]':'), 2)
                $cmdId = $parts[0]
                $words = $parts[1].Split(' ')
                $result = Dispatch $parts[0] $words
                if ($null -ne $result) { Reply $parts[0] ([string]$result) }
                if ($words[0] -eq 'quit') { $running = $false }
                continue
            }
            if ($a -and $a.kind -eq 'text') { $script:Armed = $null; Reply $a.id ('hash:' + (Hash-Text $t)) }
        } catch { if ($cmdId) { Reply $cmdId ('error:' + $_.Exception.GetType().Name) } }
    }
    """#
}

import AppKit

// AppKit lifecycle with a custom NSApplication subclass (see RemoteMacApplication).
MainActor.assumeIsolated {
    let app = RemoteMacApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}

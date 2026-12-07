import AppKit

/// Builds the menu bar. App-specific items target the app delegate; standard Edit and Window items use the
/// responder chain. While a session has focus, its view claims every key equivalent first, so only the
/// translator's local actions reach these menus from the keyboard.
enum MainMenu {
    @MainActor
    static func build(target: AppDelegate) -> NSMenu {
        let main = NSMenu()

        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                  appTarget: Bool = true) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            if appTarget { item.target = target }
            return item
        }

        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }

        // App
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        _ = submenu("RemoteMac", [
            item("About RemoteMac", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), appTarget: false),
            .separator(),
            item("Settings…", #selector(AppDelegate.showSettings(_:)), ","),
            .separator(),
            services,
            .separator(),
            item("Hide RemoteMac", #selector(NSApplication.hide(_:)), "h", appTarget: false),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], appTarget: false),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), appTarget: false),
            .separator(),
            item("Quit RemoteMac", #selector(NSApplication.terminate(_:)), "q", appTarget: false),
        ])

        // File
        _ = submenu("File", [
            item("New Connection…", #selector(AppDelegate.newConnection(_:)), "n"),
            item("New Folder…", #selector(AppDelegate.newFolder(_:)), "n", [.command, .shift]),
            .separator(),
            item("Connect", #selector(AppDelegate.connectSelected(_:)), "o"),
            item("Go to Connection…", #selector(AppDelegate.quickSwitch(_:)), "k"),
            .separator(),
            item("Close Tab", #selector(AppDelegate.closeTab(_:)), "w", [.command, .shift]),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w", appTarget: false),
            .separator(),
            item("Import…", #selector(AppDelegate.importConnections(_:)), "i", [.command, .shift]),
            item("Export…", #selector(AppDelegate.exportConnections(_:)), "e", [.command, .shift]),
        ])

        // Edit
        let edit = submenu("Edit", [
            item("Undo", Selector(("undo:")), "z", appTarget: false),
            item("Redo", Selector(("redo:")), "z", [.command, .shift], appTarget: false),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x", appTarget: false),
            item("Copy", #selector(NSText.copy(_:)), "c", appTarget: false),
            item("Paste", #selector(NSText.paste(_:)), "v", appTarget: false),
            item("Select All", #selector(NSText.selectAll(_:)), "a", appTarget: false),
            .separator(),
            item("Edit Connection…", #selector(AppDelegate.editSelected(_:)), "e"),
            item("Duplicate", #selector(AppDelegate.duplicateSelected(_:)), "d"),
            item("Delete…", #selector(AppDelegate.deleteSelected(_:)), "\u{8}"),
            .separator(),
            item("Filter Connections", #selector(AppDelegate.filterConnections(_:)), "f"),
        ])
        edit.autoenablesItems = true

        // View
        _ = submenu("View", [
            item("Toggle Sidebar", #selector(AppDelegate.toggleConnectionsSidebar(_:)), "s", [.command, .control]),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control], appTarget: false),
        ])

        // Window
        var tabItems: [NSMenuItem] = []
        for number in 1...9 {
            let tabItem = item("Tab \(number)", #selector(AppDelegate.selectTabByNumber(_:)), "\(number)")
            tabItem.tag = number
            tabItems.append(tabItem)
        }
        let windowMenu = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", appTarget: false),
            item("Zoom", #selector(NSWindow.performZoom(_:)), appTarget: false),
            .separator(),
            item("Show Next Tab", #selector(AppDelegate.selectNextTab(_:)), "\t", .control),
            item("Show Previous Tab", #selector(AppDelegate.selectPreviousTab(_:)), "\t", [.control, .shift]),
            .separator(),
        ] + tabItems + [
            .separator(),
            item("RemoteMac", #selector(AppDelegate.showMainWindow(_:)), "0"),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), appTarget: false),
        ])
        NSApp.windowsMenu = windowMenu
        return main
    }
}

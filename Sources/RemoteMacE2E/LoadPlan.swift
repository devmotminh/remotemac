import Foundation

/// The resolved options of a `load` run, including the exact set of machines it may connect.
/// Resolved once, before the operator is asked, so the confirmation names precisely what the
/// run will contact and both modes (headless and `--app`) connect only what the plan lists.
struct LoadPlan: Equatable {
    enum Mode: String {
        case headless
        case app
    }

    static let testHostAlias = "test-vps"
    static let defaultProductionSoakSeconds = 600.0
    static let defaultDryRunSoakSeconds = 90.0

    var mode: Mode
    var dryRun: Bool
    /// Production slots vps-01…vps-NN; zero for a dry run.
    var productionSlots: Int
    /// Spare production machines, connected only in place of a slot that failed to connect.
    var maxSubstitutes: Int
    var soakSeconds: Double
    var switchCount: Int
    var stagger: Double
    /// `--app <path>`: the RemoteMac.app to drive instead of the default build.
    var appPath: String?

    /// Sessions the run aims for: the test VPS plus the production slots.
    var hostCount: Int { productionSlots + 1 }

    var productionAliases: [String] {
        productionSlots > 0 ? (1...productionSlots).map(HostSelection.alias) : []
    }

    /// Labels of the spare production machines (the report names a headless substitute after
    /// the slot it replaces).
    var substituteAliases: [String] {
        maxSubstitutes > 0 ? (1...maxSubstitutes).map { "vps-sub\($0)" } : []
    }

    /// Every machine the run may connect, in connect order: the test VPS, the production slots,
    /// then the spares.
    var plannedConnections: [String] {
        [Self.testHostAlias] + productionAliases + substituteAliases
    }

    var contactsProduction: Bool { productionSlots > 0 }

    static func resolve(_ args: Arguments) throws -> LoadPlan {
        try args.rejectUnknown(["hosts", "soak-seconds", "switches", "stagger", "app", "dry-run"])
        if args.string("dry-run") != nil {
            throw HarnessError("--dry-run takes no value")
        }
        let dryRun = args.flag("dry-run")
        let mode: Mode = args.flag("app") || args.string("app") != nil ? .app : .headless

        let productionSlots: Int
        if dryRun {
            // A dry run contacts the test VPS only, whatever the mode.
            guard args.string("hosts") == nil else {
                throw HarnessError("--hosts cannot be combined with --dry-run: a dry run connects the test VPS only")
            }
            productionSlots = 0
        } else {
            let hostCount = try args.int("hosts", default: 10)
            switch mode {
            case .headless:
                guard (1...10).contains(hostCount) else { throw HarnessError("--hosts must be 1…10") }
            case .app:
                guard (2...10).contains(hostCount) else { throw HarnessError("--app needs --hosts 2…10") }
            }
            productionSlots = hostCount - 1
        }

        let soakSeconds = try args.double("soak-seconds",
                                          default: dryRun ? defaultDryRunSoakSeconds : defaultProductionSoakSeconds)
        guard soakSeconds > 0, soakSeconds.isFinite else { throw HarnessError("--soak-seconds must be positive") }
        let switchCount = try args.int("switches", default: 30)
        guard switchCount >= 1 else { throw HarnessError("--switches must be at least 1") }
        let stagger = try args.double("stagger", default: 2)
        guard stagger >= 0, stagger.isFinite else { throw HarnessError("--stagger must not be negative") }

        return LoadPlan(mode: mode, dryRun: dryRun, productionSlots: productionSlots,
                        maxSubstitutes: productionSlots > 0 ? LoadCommand.maxSubstitutes : 0,
                        soakSeconds: soakSeconds, switchCount: switchCount, stagger: stagger,
                        appPath: args.string("app"))
    }

    /// The machines line of the operator confirmation: every alias the run may connect, with
    /// the counts.
    var confirmationMachines: String {
        let testHost = "the test VPS (\(Self.testHostAlias))"
        guard contactsProduction else {
            return "1 machine: \(testHost) only; no production machine is contacted"
        }
        let slots = productionSlots == 1 ? productionAliases[0] : "\(productionAliases[0])…\(productionAliases[productionSlots - 1])"
        let spares = substituteAliases.count == 1 ? substituteAliases[0] : "\(substituteAliases[0])…\(substituteAliases[maxSubstitutes - 1])"
        let machine = productionSlots == 1 ? "machine" : "machines"
        return "\(hostCount) machines: \(testHost) and \(productionSlots) production \(machine) (\(slots)), "
            + "plus up to \(maxSubstitutes) substitute production machines (\(spares)) only for slots that fail to connect "
            + "(at most \(plannedConnections.count) machines in total)"
    }

    /// The actions line of the operator confirmation.
    var confirmationActions: String {
        var actions: [String] = []
        switch mode {
        case .headless:
            actions.append("type into the test VPS through the Run dialog to start a PowerShell workload, and measure frame rates")
        case .app:
            actions.append("launch RemoteMac.app, type into the test VPS through the Run dialog to start a PowerShell agent "
                + "confined to windows it opens, and measure frame rates and tab switches")
        }
        if contactsProduction {
            actions.append(String(format: "connect every production machine view-only (no input, clipboard and audio off), "
                + "hold the sessions at most %.0f minutes, then disconnect them (never log off)", ProductionTimeLimit.limitSeconds / 60))
        }
        return actions.joined(separator: "; ")
    }
}

/// The cap on how long production machines stay connected, shared by both load
/// modes. The clock starts at the first production connect; production work stops at the
/// safety margin, which leaves time to disconnect within the limit.
struct ProductionTimeLimit {
    static let limitSeconds = 15.0 * 60
    static let safetySeconds = 14.0 * 60

    private(set) var firstConnect: Double?

    /// A production connect was started at `time`; only the first one starts the clock.
    mutating func productionStarted(at time: Double) {
        if firstConnect == nil { firstConnect = time }
    }

    /// Seconds since the first production connect, or nil before it.
    func elapsed(at now: Double) -> Double? {
        firstConnect.map { now - $0 }
    }

    /// The one check both modes use: whether production sessions may stay up for more work.
    /// Always true before any production connect.
    func allowsProductionWork(at now: Double) -> Bool {
        (elapsed(at: now) ?? 0) < Self.safetySeconds
    }

    /// The report note when production stayed connected past the limit, if it did.
    static func overrunNote(productionSeconds: Double?) -> String? {
        guard let productionSeconds, productionSeconds > limitSeconds else { return nil }
        return String(format: "Production connected time %.0f s exceeded the %.0f-minute limit.", productionSeconds, limitSeconds / 60)
    }
}

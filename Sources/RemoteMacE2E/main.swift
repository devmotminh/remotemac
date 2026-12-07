// End-to-end harness: keystroke latency against Windows App, Vietnamese Telex typing, the
// 10-session load test, hidden-tab traffic and clipboard round trips.
// See scripts/e2e-*.sh and docs/e2e-testing.md.
import Foundation

let usage = """
Usage: RemoteMacE2E <subcommand> [options]

  selftest                              Unit checks of the pure logic (no network, no GUI).
  hidden   [--visible-seconds 20] [--hidden-seconds 30]
                                        Inbound bytes visible vs hidden (headless, test VPS).
  load     [--hosts 10] [--soak-seconds 600] [--switches 30] [--app [path]] [--dry-run]
                                        10-session load test. --dry-run connects the test VPS only,
                                        with or without --app. Production is capped at 15 minutes.
  latency  --client remotemac|windowsapp|both [--test typing|scroll|both] [--trials 25] [--warmups 5]
                                        Keystroke/scroll-to-photon latency (GUI).
  telex    [--skip-remote]              Vietnamese Telex typing into Notepad, Edge and PowerShell (GUI).
  clipboard [--skip-files]              Text, image and file clipboard round trips (GUI).

Common: --report-dir <dir> (default plans/reports/e2e under the package root).
"""

let exitCode: Int32 = {
    Cleanup.shared.installSignalHandlers()
    defer { Cleanup.shared.runAll() }
    do {
        let args = try Arguments(Array(CommandLine.arguments.dropFirst()))
        switch args.subcommand {
        case "selftest": return SelfTest.run()
        case "hidden": try HiddenCommand.run(args)
        case "load": try LoadCommand.run(args)
        case "latency": try LatencyCommand.run(args)
        case "telex": try TelexCommand.run(args)
        case "clipboard": try ClipboardCommand.run(args)
        case nil, "help", "--help":
            print(usage)
            return args.subcommand == nil ? 2 : 0
        default:
            Log.info("Unknown subcommand \(args.subcommand ?? "")")
            print(usage)
            return 2
        }
        return 0
    } catch {
        Log.info("error: \(error)")
        return 1
    }
}()
exit(exitCode)

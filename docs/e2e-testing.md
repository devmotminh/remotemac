# End-to-end testing

`RemoteMacE2E` is a command-line harness that drives RemoteMac (and, for the latency baseline, Microsoft Windows App) against a real Windows machine. The wrappers are `scripts/e2e-*.sh`. Unit tests (`swift test`) never need any of this.

## Safety first

Connecting over RDP with an account takes over that account's desktop session, and disconnecting leaves it disconnected. If anything runs unattended on the test machine (scheduled GUI automation, a browser someone is using), an E2E run can break it, and typed keys can land in the wrong window. So the harness:

- asks you to type `idle` on the terminal before every connection, with no flag or environment variable that skips it;
- types only into windows it opened itself, each titled with a per-run nonce, and aborts the whole run the moment the foreground window is not the expected one;
- treats every machine except the test host as view-only: it connects, watches and disconnects, and never sends input.

Use a dedicated test machine and account.

## Setup

1. Build the app: `scripts/build-freerdp.sh` once, then `scripts/build-app.sh` (produces `out/RemoteMac.app`).
2. Give your terminal Accessibility and Screen Recording permission (System Settings → Privacy & Security).
3. Describe the test host in `~/.config/remotemac/test-host.json`:

   ```json
   {
     "host": "test-host.example",
     "port": 3389,
     "username": "tester",
     "keychainService": "remotemac-test-vps",
     "label": "my test box",
     "loadTestSource": "/path/to/connections.xml",
     "loadTestCount": 9
   }
   ```

   `label` only appears in the confirmation prompt. `loadTestSource` (an mRemoteNG file) and `loadTestCount` are needed only for the load test.
4. Store the password in the Keychain: `security add-generic-password -s remotemac-test-vps -a tester -w`.

Reports are written as JSON plus Markdown to `plans/reports/e2e/` (ignored by git). They never contain hosts, user names or passwords; the test host is called `test-vps` and load-test machines `vps-01`, `vps-02` and so on.

## Runs

| Script | What it checks | Needs the Mac's screen |
|---|---|---|
| `scripts/e2e-selftest.sh` | The harness's own offline checks. Connects nothing. | no |
| `scripts/e2e-hidden.sh` | Inbound bytes with a session visible vs hidden, under a controlled PowerShell workload (about 2 min). | no |
| `scripts/e2e-telex.sh` | Vietnamese typing with the macOS Telex input method into Notepad, Edge and PowerShell, plus ⌘C/⌘V/⌘Z. Restores the input source and the pasteboard. | yes |
| `scripts/e2e-clipboard.sh` | Text, image and file clipboard both ways (1 KB, 50 MB, a folder, a Vietnamese file name) in a temporary folder that is deleted afterwards. | yes |
| `scripts/e2e-latency.sh --client both` | Keystroke- and scroll-to-photon latency, RemoteMac vs Windows App, ABBA blocks. | yes |
| `scripts/e2e-load.sh --app` | The test host plus up to `loadTestCount` view-only machines for a 10-minute soak, with a hard cap on how long the others stay connected. `--dry-run` connects only the test host. | yes |
| `scripts/e2e-all.sh` | All of the above in order. | yes |

For the GUI runs, use an unlocked Mac that nobody else is using.

If Windows App cannot be automated, the latency report marks its half `PENDING-USER`. Connect Windows App to the test host by hand and run:

```bash
scripts/e2e-latency.sh --client windowsapp --attach --compare plans/reports/e2e/<the latency report>.json
```

## Live integration test

`LiveSessionIntegrationTests` connects only when `REMOTEMAC_LIVE_TESTS=1` is set and `test-host.json` exists. It sends no input to the host. The opt-in mRemoteNG check in `MRemoteNGImporterTests` runs only when `REMOTEMAC_MRNG_FIXTURE` points at a local file, and it asserts counts only.

# Kopumi

A smart clipboard manager for macOS 26+ (Apple Silicon). It lives in the menu bar: tap ⌘V to paste as usual, hold ⌘V to search your history by words or meaning and run AI actions on a clip. Everything stays on your Mac unless you run a cloud action through your own AI CLI.

## Develop

```sh
./run.sh                      # build, bundle, sign, launch (logs in the terminal)
.build/debug/Kopumi --check   # self-checks (no UI)
.build/debug/Kopumi --check-ai          # real on-device models
.build/debug/Kopumi --snapshot <dir>    # render the panel and windows to PNGs offscreen
```

`swift build` needs only the Xcode Command Line Tools; `run.sh` and `release.sh` need Xcode itself (see [Shortcuts](#shortcuts)). `run.sh` signs with your "Apple Development" certificate if you have one, so macOS keeps Kopumi's permission across rebuilds; otherwise it signs ad-hoc and may ask again.

**The permission** is what `AXIsProcessTrusted()` reports: the ⌘V key tap and pasting need it. macOS calls its page Accessibility (26), Device Control and Data Access (27.0–27.2) and System & App Protection Override (27.3 and later). From 27.3 a new app gets no switch there: click +, pick Kopumi, then Override System Protections. "Choose Apps" isn't enough, although `AXIsProcessTrusted()` is true then too, so Kopumi asks macOS about all apps (`ControlAccess.swift`).

**Open at login** (Settings ▸ General, or the first-run window) registers the launch agent that `run.sh` puts in the bundle: macOS starts Kopumi at login and again after a crash. Quit and Force Quit stay quit. Switching it restarts Kopumi. A copy started from a terminal is never handed to macOS.

### Capture latency and energy

Capture is event-driven: a ⌘C/⌘X seen by the key tap ticks at +40/+150/+400 ms and names the source app at the key press. Other copies (menu, drag, scripts) rely on one timer, 250 ms for 3 s after a copy or an app switch and 1 s otherwise, paused while the screens or the system sleep. Signposts (subsystem `com.daliys.kopumi`, category `capture`):

- `copy`: from the key press reaching the main thread to the stored clip. Its begin message gives the tap→main hop (`tap→main N ms`): add that to the interval. A `seen` event marks when the pasteboard moved. The end message is `stored`, `dropped`, `not stored` or `no change in 400 ms`. Target: p50 under 60 ms.
- `hold`: the ⌘V hold timer, from its start to the moment it fires. The end message says how late it fired (`fired, late N ms`) or `cancelled`. Target: p95 within 20 ms of the hold delay.

To read them, open Instruments ▸ Points of Interest (or the os_signpost instrument) attached to Kopumi, or run:

```sh
log stream --predicate 'subsystem == "com.daliys.kopumi" AND category == "capture"' --signpost --style compact
```

Idle (no copies, panel closed), Activity Monitor's Energy tab should show "Preventing App Nap: No". The `.latencyCritical` activity runs only while ⌘ is down or the panel is open.

### Hold ⌘C, QR codes and text in pictures

⌘C always copies at once. Held for 400 ms (Settings → "Hold ⌘C for actions") it opens the panel on that copy with its actions: 1–9 or ↩ runs one. ↩ on a result replaces the selection it was copied from, but only while the same selection in the same window still has the keyboard; otherwise nothing is pasted and the result stays on screen. If the app copied nothing within 150 ms more (`defaults write com.daliys.kopumi copyLandMs -int 300` for a slow app), the panel stays closed.

QR, Aztec and Data Matrix codes in pictures are read on this Mac and found by search; their content is never synced as text or shown in the title.

Kopumi has no Screen Recording permission. To copy text off the screen, take a screenshot to the clipboard (⌃⌘⇧4) and press ⌘⇧T within 4 seconds. A picture picked in the panel for a terminal or a code editor pastes its text; ⌥↩ pastes the picture.

Why there is no "Copy Text from Screen Region…" menu item: tested on macOS 27.2.1 (2026-12-23) with a throwaway app that had no Screen Recording permission. Its `screencapture -x -R…` child failed ("could not create image from rect"; the log says "The user declined TCCs for application, window, display capture"). `screencapture` has macOS check Screen Recording for the app that started it (its `check-allow-on-responsible-process` entitlement), so Kopumi would need the permission itself. The interactive `-i -c` form was started twice, but no region was captured, so it wasn't tested by itself; the same entitlement applies to it.

### Fix in place

Hold ⌘C on selected text and choose "Fix in place": the model on this Mac fixes spelling, grammar and punctuation, and the result replaces the selection by itself, but only when the change is proofread-sized. That means at most 15% of the words, the same sentences and line breaks, and the same numbers, links, @mentions, `code`, emoji and names. The notice lists what changed; ⌘Z takes it back, or "Undo Last Fix" in the menu. Anything bigger is shown as a diff first: ↩ applies, esc discards. In a very short text one typo is already more than 15%, so it is shown first too.

The fix is pasted as plain text, so bold text and links inside the selection lose their formatting (⌘Z brings it back).

The clipboard is put back as it was, and the fixed text is never saved as a clip. No cloud CLI is ever used here. Code, links, secrets, code editors and terminals are left alone, as is text over 3,000 characters. Settings → "Fix in place" records a shortcut that does the same without ⌘C (off by default). In apps that don't show Kopumi an editable selection, "Fix grammar & spelling" shows its result in the panel as before. Kopumi asks Electron apps (Slack) to show it, so there it may work only from the second try.

### Your own actions

In the panel, ⇥ then type to ask something about the clip: ↩ asks the model on this Mac, ⌥↩ your cloud CLI. ⌘S on the answer keeps the prompt as an action. ⌘⇧1–9 run the first nine actions from anywhere in the panel; macOS takes ⌘⇧3, 4 and 5 for screenshots first, unless you turn those off. The actions you use most for this kind of clip in this app come first.

Each action is a JSON file in `~/Library/Application Support/Kopumi/Actions/`, read again as soon as it changes:

```json
{
  "id": "skus", "name": "Extract SKUs", "symbol": "tag",
  "kinds": ["text", "table"], "apps": ["com.apple.mail"],
  "steps": [{"regexExtract": {"pattern": "SKU-\\d+"}}, "dedupeLines", {"join": {"sep": ", "}}],
  "ai": {"engine": "onDevice", "prompt": "Sort these for {{app}}: {{text}}"},
  "output": "paste"
}
```

- `steps` run in order: `extractURLs`, `trim`, `dedupeLines`, `sortLines`, `upper`, `lower`, `title`, `cleanURL`, `prettyJSON`, `minifyJSON`, `base64Encode`, `base64Decode`, `urlEncode`, `urlDecode`, `regexExtract` (`pattern`), `regexReplace` (`pattern`, `with`), `join` and `split` (`sep`). There are no shell steps. A regex step stops after 200 ms of work, so a very long clip may be too much for it.
- `ai` is optional and runs last, `onDevice` or `cloud`. Its prompt knows `{{text}}`, `{{app}}`, `{{lang}}` and `{{date}}`. A cloud prompt asks before its first run, and again when you change it.
- `output`: `paste`, `copy` (clipboard and history) or `clip` (history only).
- `symbol`, `apps`, `steps`, `ai` and `output` may be left out, but an action needs steps or a prompt.

Settings → Actions imports files, hides or copies the built-in actions, and lists files that couldn't be read.

### Where a clip came from

At ⌘C Kopumi reads the front window through Accessibility, off the main thread and for at most 50 ms of the copy's time: the page (or the document) and the window title. They are kept in the clip's `meta` (`src`, `srcTitle`, `srcLabel`) and shown in the preview. In the panel ⌘O opens the source, a web page at the passage; ⌥⇧↩ pastes the clip with a citation (a Markdown quote, a formatted quote, or a comment in editors and terminals); `from:github` finds clips by source.

- Query strings lose everything but `q`, `id`, `v` and `p`; fragments and logins are dropped.
- Nothing is kept for secrets, ignored apps, private browser windows or while paused.
- A private window is known only by its title, which Kopumi knows in Chrome's languages and in common ones for Safari and Firefox. If yours isn't recognised, add the browser to Settings → ignored apps.
- Copies made from a menu count only when the browser names the page and it's still the front window.
- Copying the same text again elsewhere keeps the first source.
- Window titles and file locations don't sync unless Settings → Sync → "Sync source window titles" is on.

### AI agents (MCP)

Settings → Agent access (off by default) lets AI agents on this Mac, such as Claude Code, Codex and Cursor, read the clipboard history over MCP. The section has a button per agent that copies its setup command:

```sh
claude mcp add kopumi -- "/Applications/Kopumi.app/Contents/MacOS/Kopumi" --mcp
```

- Tools: `recent`, `search`, `get_clip` (in parts) and `add_clip`. `add_clip` never changes the clipboard, here or on paired devices, and leaves text that is already in the history as it is; it can offer the clip with a button for you to click.
- The first call of each agent asks you: Allow for session, Always or Deny. Until you answer, the agent is told to try again.
- Agents see clips used in the last 24 hours (or 1 hour, 7 days) and pins. They never see secrets, one-time codes, or clips from ignored, password-manager and banking apps. Secrets recognised inside other clips become `[redacted:api-key]`. That is a safety net, not a guarantee: what an agent reads goes to its AI model.
- Pausing Kopumi pauses agents too. The menu-bar icon shows a dot after each read, and Settings lists the calls of the last 7 days.
- `Kopumi --mcp` only passes lines between the agent and the running app, over `~/Library/Application Support/Kopumi/agent.sock` (readable only by you). It never opens the database.

### Shortcuts

Three actions in Apple's Shortcuts app, listed under Kopumi:

- **Get Recent Clips**: the text of your 1–50 latest clips, newest first.
- **Find Clips**: the clips the panel finds by these words, up to 30. Filters such as `type:url` and `app:safari` work; search by meaning isn't used.
- **Save Text to Kopumi**: saves and syncs a text like a copy; the clipboard doesn't change. A text that looks like a secret is stored as one. It also works while Kopumi is paused.

The first two work only with Settings → Agent access → "Allow Shortcuts to read the history" on (off by default). They follow the same rules as agents: the same time window and "Only pinned clips", nothing while Kopumi is paused, never secrets, one-time codes or clips from ignored, password-manager and banking apps, and secrets inside other clips become `[redacted:api-key]`. Pictures, files and texts over 1 MB are left out. Each read shows the menu-bar dot and a line "Shortcuts" in the log.

With "Open at login" on and Kopumi quit, macOS starts a copy of its own for the action. That copy runs the action first, without an icon, capture or key tap, and then hands over to launchd's copy (`HandOver.swift`). While it waits it holds `running.lock`, so only one copy has the history open. Nothing tells a copy why it was started, so one that doesn't become the front app waits 3 seconds for an action before it hands over.

A shortcut runs from a terminal too:

```sh
shortcuts run "My Kopumi shortcut" | cat
```

Shortcuts only knows the actions listed in `Kopumi.app/Contents/Resources/Metadata.appintents`. Xcode's own builds make that folder; `swift build` doesn't, so `run.sh` runs Xcode's tool on the output of `swift build` and stops if the three actions aren't in it:

```sh
xcrun appintentsmetadataprocessor --force --no-app-shortcuts-localization \
  --output Kopumi.app/Contents/Resources --module-name Kopumi \
  --source-file-list <build>/Kopumi.SwiftFileList --swift-const-vals-list <list of .swiftconstvalues files> \
  --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
  --sdk-root "$(xcrun --sdk macosx --show-sdk-path)" --xcode-version <build number> \
  --platform-family macOS --deployment-target 26.0 --target-triple arm64-apple-macos26.0
```

`<build>` is `.build/out/Intermediates.noindex/Kopumi.build/Debug/Kopumi-p.build/Objects-normal/arm64` (or `Release`). The tool comes only with Xcode (tried with 27.3, build 27C47), and the `.swiftconstvalues` files only with SwiftPM's default build system, not with `--build-system native`.

## Release

```sh
./release.sh 0.2                               # → .build/Kopumi-0.2.dmg, notarized and stapled
SKIP_NOTARIZE=1 SIGN_ID=- ./release.sh 0.2     # dry run without an Apple account
```

One-time setup (paid Apple Developer Program): a **Developer ID Application** certificate in your login keychain, and notarization credentials stored with `xcrun notarytool store-credentials kopumi-notary`. Details are in the header of `release.sh`.

## Sync and Android

Clips sync end-to-end encrypted between the Mac and Android through a small relay you host. Devices only make outbound connections to it, so any mix of Wi-Fi and mobile data works. Wire format and shared test vectors: [protocol/](protocol/SYNC.md).

- Relay server: [KopumiWeb](https://github.com/ForkHorizon/KopumiWeb)
- Android app: [KopumiAndroind](https://github.com/ForkHorizon/KopumiAndroind) (keeps a copy of `protocol/`, as does the relay: `scripts/sync-protocol.sh` is the only way to copy it)

On the Mac: Settings → Sync → enter the relay address → Turn On Sync → Add Device, scan the QR code from the Android app (Settings → Scan Pairing Code) and click Add when the Mac asks. A code works once, for 10 minutes. The same list removes a device; for a lost one, also change the sync key. The relay must be up to date before devices can be added.

With an iPhone on the account, ⇧⌘↩ in the panel, "Send to iPhone" in a clip's actions or "Send Latest to iPhone" in the menu shows the clip there as a notification, even while Kopumi is closed on it. Secrets are never sent. The relay needs an Apple key for it (its README, "Push to iPhones").

Settings → Android grants the phone what only adb can (saving every copy needs READ_LOGS): turn on Wireless debugging on the phone and enter its pairing code, pairing address and connect address. Kopumi runs your own `adb` (Android platform-tools). `.build/debug/Kopumi --check-adb <ip:port> [<pairing ip:port> <code>]` runs the same steps from a terminal.

```sh
node protocol/gen-vectors.mjs && node protocol/gen-fuzz.mjs   # shared vectors + sync scenarios/fuzz (reproducible)
./scripts/sync-protocol.sh                            # after any protocol/ change: rehash, copy to Android + relay
.build/debug/Kopumi --check-sync http://localhost:8787   # with a local relay running (KopumiWeb: npm start)
```

See [PLAN.md](PLAN.md) and [PLAN-ANDROID.md](PLAN-ANDROID.md) for the design and roadmap.

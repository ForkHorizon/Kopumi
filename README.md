# Kopumi

A smart clipboard manager for macOS 26+ (Apple Silicon). It lives in the menu bar: tap ⌘V to paste as usual, hold ⌘V to search your history by words or meaning and run AI actions on a clip. Everything stays on your Mac unless you run a cloud action through your own AI CLI.

## Develop

```sh
./run.sh                      # build, bundle, sign, launch (logs in the terminal)
.build/debug/Kopumi --check   # self-checks (no UI)
.build/debug/Kopumi --check-ai          # real on-device models
.build/debug/Kopumi --snapshot <dir>    # render the panel and windows to PNGs offscreen
```

Needs only the Xcode Command Line Tools. `run.sh` signs with your "Apple Development" certificate if you have one, so macOS keeps the Accessibility permission across rebuilds; otherwise it signs ad-hoc and may ask again.

### Capture latency and energy

Capture is event-driven: a ⌘C/⌘X seen by the key tap ticks at +40/+150/+400 ms and names the source app at the key press. Other copies (menu, drag, scripts) rely on one timer, 250 ms for 3 s after a copy or an app switch and 1 s otherwise, paused while the screens or the system sleep. Signposts (subsystem `com.daliys.kopumi`, category `capture`):

- `copy`: from the key press reaching the main thread to the stored clip. Its begin message gives the tap→main hop (`tap→main N ms`): add that to the interval. A `seen` event marks when the pasteboard moved. The end message is `stored`, `dropped`, `not stored` or `no change in 400 ms`. Target: p50 under 60 ms.
- `hold`: the ⌘V hold timer, from its start to the moment it fires. The end message says how late it fired (`fired, late N ms`) or `cancelled`. Target: p95 within 20 ms of the hold delay.

To read them, open Instruments ▸ Points of Interest (or the os_signpost instrument) attached to Kopumi, or run:

```sh
log stream --predicate 'subsystem == "com.daliys.kopumi" AND category == "capture"' --signpost --style compact
```

Idle (no copies, panel closed), Activity Monitor's Energy tab should show "Preventing App Nap: No". The `.latencyCritical` activity runs only while ⌘ is down or the panel is open.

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

On the Mac: Settings → Sync → enter the relay address → Turn On Sync, then scan the QR code from the Android app (Settings → Scan Pairing Code).

```sh
node protocol/gen-vectors.mjs && node protocol/gen-fuzz.mjs   # shared vectors + sync scenarios/fuzz (reproducible)
./scripts/sync-protocol.sh                            # after any protocol/ change: rehash, copy to Android + relay
.build/debug/Kopumi --check-sync http://localhost:8787   # with a local relay running (KopumiWeb: npm start)
```

See [PLAN.md](PLAN.md) and [PLAN-ANDROID.md](PLAN-ANDROID.md) for the design and roadmap.

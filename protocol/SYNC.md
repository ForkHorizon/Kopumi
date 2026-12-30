# Kopumi sync protocol v2

> **Canonical copy:** `KopumiMacOs/protocol/`. Edit it only there, then run `KopumiMacOs/scripts/sync-protocol.sh`: it rewrites `PROTOCOL.sha256` and copies the folder byte for byte to `KopumiAndroind/protocol/` and `KopumiWeb/protocol/`. Each repo's CI runs `node protocol/check-hash.mjs`, which fails if its copy was edited; next to a checkout of KopumiMacOs it also fails if the copy is out of date.

Every device (Mac, Android) talks only to the **relay**: an HTTPS + WebSocket mailbox that stores encrypted records. Devices never need to reach each other (**LAN** is a shortcut for pictures, and the only way for files over 8 MB), so any mix of networks works (Wi-Fi, mobile data, different NATs), and a device that was offline catches up when it comes back.

## Keys
- `accountKey`: 32 random bytes, created by the first device. Reaches a new device sealed to that device's own key (**Invites**), never in the clear and never in the QR code.
- `encKey   = HKDF-SHA256(ikm: accountKey, salt: empty, info: "kopumi-enc-v1",  32 bytes)`
- `accountId`: random lowercase UUID.
- `deviceToken`: 32 random bytes as 64 lowercase hex characters, made by each device for each account it joins. The relay stores `tokenHash = hex(SHA-256(the 64 characters))`.
- `devicePriv` / `devicePub`: the device's X25519 pair, made with its token. All X25519 keys and shared secrets here are the raw 32 bytes (RFC 7748), standard base64 in JSON.
- `authToken = hex(HKDF-SHA256(ikm: accountKey, salt: empty, info: "kopumi-auth-v1", 32 bytes))`: the **shared token** of apps from before T39. Now only for registering a device (below).

The relay sees `accountId`, token hashes, public keys, sealed keys and ciphertext, and about each device its id, name, platform and when it last called. It can't derive any key. Names are for the device list only and may be empty.

## Devices (T39)
Each device has a row at the relay: `devId` (the same id as `dev` and `deviceId`), `tokenHash`, `name`, `platform` (`macOS`, `Android`, `iOS`), `pub`, `lastSeen`.

- **Registering**: `POST /devices` with the device's own `devId`, `tokenHash`, `pub`, `name`, `platform`. A device that **creates** an account sends its own token as the bearer: the account is claimed without a shared token. A device that was paired before T39 (or joined with a `kopumi://pair` link) sends `authToken`. From then on it uses only its own token. Registering changes nothing about clips: no cursor reset, nothing marked for sending again. It is idempotent per `devId`.
- **A relay from before T39** answers `404`: use `authToken` everywhere and ask again after a restart.
- **Mixed versions**: old apps go on with the shared token. The list shows them as one row, `devId: "legacy"`, `legacy: true`.
- **Removing** (`DELETE /devices/<devId>`): that device's next request gets `410 {"error":"removed"}`, its sockets close (code 4410). Nothing changes for the others. It can't register again with the shared token; only a new invite brings it back. Removing `legacy` ends the shared token the same way. While the shared token works, a removed device that kept the account key could still derive it: apps say so when they remove a device.
- A device that removes **itself** (sync turned off there) just loses its row. When no device and no shared token is left, nobody could read the account again, and the relay wipes it.
- `410 removed` is final for the app: "This device was removed from sync". It never falls back to `authToken`. Clips already on it stay there.
- **The relay lost the account** (a pull says `"account": false`, or a registered token gets `401`): register once more, then go on. A device that isn't sure the relay knows it (the reply was lost, its database was replaced) registers with `authToken`, and on `401` or `410` with its own token; only when both fail is it unpaired or removed.

## Invites (T39)
```
kopumi://join?r=<relay base URL, percent-encoded>&a=<accountId>&i=<base64url(i)>&e=<base64url(inviterPub)>
```
`i`: 16 random bytes; `inviterPub`: a one-time X25519 key. Shown as a QR code (and copyable text) after "Add device", only while the invite is open. It holds no account key, works once and for 10 minutes. `https` only (plain `http` for localhost in debug builds).

- `inviteId = hex(HKDF(i, "kopumi-invite-id"))`, `macKey = HKDF(i, "kopumi-invite-mac")` (HKDF as above: SHA-256, empty salt, 32 bytes). `i` never reaches the relay.
1. Inviter: `POST /invites {"id": inviteId}`. It keeps `i` and `inviterPriv` in memory only.
2. Joiner: makes its token and key pair, then `POST /invites/<inviteId>/join` (no token) with `devId`, `tokenHash`, `pub`, `name`, `platform`, `mac = hex(HMAC-SHA256(macKey, devicePub (32 bytes) ‖ tokenHash (64 hex characters) ‖ devId))`. The relay stores the first join, refuses any other with `409`, and sends `{"join": inviteId}` to the account's sockets.
3. Inviter: `GET /invites/<inviteId>`, checks `mac` (the relay could forge a join, but not its MAC; a wrong one ends the invite), and asks the user: "Add <name> (<platform>)?".
4. Yes: `wrapped = base64(nonce(12) ‖ AES-256-GCM ‖ tag(16))`, key `HKDF(X25519(inviterPriv, devicePub), "kopumi-wrap-v1")`, AAD = UTF-8 of `accountId ‖ devId`, plaintext = the account keys of every epoch, oldest first, 32 bytes each (one key if it never changed). `POST /invites/<inviteId>/accept {"wrapped", "ep": its epoch}` creates the device's row and deletes the invite. No: `DELETE /invites/<inviteId>`.
5. Joiner: polls `GET /invites/<inviteId>/key` with its own token every 2 s (`202` = waiting, `404` = declined or expired), opens `wrapped` with `X25519(devicePriv, inviterPub)`, and is paired. The relay drops `wrapped` at its first other request.

Joining marks this device's **live** clips for sending, never tombstones. A device that is already paired asks first, with Cancel as the default, and keeps its old pairing until the new key has arrived.

**Old links** `kopumi://pair?r=…&a=…&k=<base64url(accountKey)>` hold the account key forever. Apps still read them (with a warning) and no longer make them. They work only while the account's shared token does.

## Key epochs (T39, opt-in)
Removing a device stops it at the relay, but it still knows `accountKey`. "Lost or stolen: also change the sync key" starts epoch `e + 1` with a new random key (the first key is epoch 0). Nobody pairs again, and nothing is encrypted again: old records stay on their epoch.

- `POST /epochs {"ep": e+1, "remove": <devId>, "pub": senderPub, "keys": {<devId>: wrapped, …}}`, one entry for every device that stays, the sender too. `senderPub` is a one-time X25519 key. Each `wrapped` is sealed as above with key `HKDF(X25519(senderPriv, devicePub) ‖ key of epoch e, "kopumi-epoch-v1")`, AAD = UTF-8 of `accountId ‖ devId ‖ <e+1 in decimal>`, plaintext = the new key. The previous key is part of it so that the relay, which hands out the public keys, can neither read nor plant a key.
- The relay does it in one step: removes the device, ends the shared token and all open invites, stores the keys, and sends the others a `{"seq"}` hint. `409` when `ep` isn't newer or `keys` doesn't match the devices that stay: read the list and try again.
- Every envelope has `ep` (clear, 0 when missing), and every pull reply the account's. A device that sees one newer than its own first gets its keys: `GET /epochs?since=<its epoch>`, opened in order. A push below the account's epoch gets `409 {"error":"old epoch"}`: get the keys, seal again.
- New records and blobs use the newest key. A blob carries no epoch: try the keys, newest first.
- `authToken` is derived from the newest key.
- Clips the removed device had already received can't be taken back.

## Record
Plaintext = UTF-8 JSON of one clip (field order doesn't matter; a missing optional field means null):
```json
{"v":2,"id":"<uuidv7>","createdAt":0,"updatedAt":0,"lastUsedAt":0,"lastUsedBy":"<uuidv7>","deviceId":"<uuidv7>",
 "kind":"text","sourceApp":null,"text":"…","title":null,"titleAt":0,"titleSrc":null,"meta":null,
 "contentHash":"text:<sha256 hex>","pinned":false,"pinnedAt":0,"derivedFrom":null,"deleted":false}
```
- Times are Unix milliseconds. `meta` is a JSON-object string (as stored) or null.
- `deviceId` is the device that **created** the clip; `lastUsedBy` the device that last copied or pasted it.
- `pinnedAt`, `titleAt`: when `pinned` / `title` were last set. `titleSrc`: `"auto"` (made on a device, stamped
  with `createdAt`), `"user"`, or null when there is no title.
- `explicitAt` (ms) and `sendTo` (a device id, null = any), both optional and left out when null (T38): when the user
  last sent this clip to another device **on purpose** (Android's selection menu, share sheet, Direct Share or
  "Save clipboard" notification button), and to which one. An app from before T38 keeps them as unknown fields, so `v`
  stays 2. See "Explicit send" for what a receiver does.
- `name` and `nameAt`, `template` and `templateAt` (T47), all optional and left out when null, false or 0: the user's short
  name for a pin (at most 32 characters), whether the clip is a template (TEMPLATE.md), and when each was last set. An app
  from before T47 keeps them as unknown fields, so `v` stays 2; once updated it moves them to where its own live.
- **v1 records** (no `pinnedAt`, `titleAt`, `titleSrc`, `lastUsedBy`) read as `pinnedAt = titleAt = 0`,
  `titleSrc = "auto"` if there is a title, `lastUsedBy = deviceId`.
- **Unknown fields are kept**: a device stores the fields it doesn't know (and a higher `v`) and sends them back
  unchanged. It writes `v = max(received v, its own)`, never lower.
- `contentHash` = `<prefix>:` + lowercase hex SHA-256 of the raw UTF-8 bytes, no normalization. Prefixes: `text`, `files`, `image`. Tombstones: `deleted:<id>`.
- Tombstone (`deleted: true`): `text`, `title`, `meta`, `name` are null, `template` is false.
- Never sent: sensitive clips, embeddings, OCR text, rich-text blobs. Images send their picture as a separate blob (below).
- A receiver runs its own secret classifier on incoming text and stores matches as sensitive (never indexed, never pushed back). Once a clip is sensitive it stays so. Its tombstone still goes out when the clip came from another device (it holds no content).

## Image and file blobs
The picture of an `image` clip, or the contents of a single copied file (`files` clip whose `meta` has `"file": "<name>"`, up to 8 MB), travels next to its record: `PUT /v1/a/{accountId}/blobs/{clipId}` (body: sealed text, `Content-Type: text/plain`) → `204`; `GET` the same path → `200` sealed text, or `404` if not there (yet, or expired). Sealed like a record but with AAD = UTF-8 of `"blob:" + clipId`; plaintext = `<mime>\n<image bytes>` (e.g. `image/png`). The device that captured the image uploads it once, before pushing the record; receivers download contents they don't have for such clips from other devices (a file is saved under its `meta.file` name) (created in the last 7 days). Max ~8 MB of image (bigger ones are re-encoded as JPEG or skipped). The relay keeps blobs 7 days in their own per-account budget (oldest dropped first when full); a failed upload or download is retried later and never stops the records from syncing.

**Thumbnail and size in `meta` (T14).** An `image` record may carry, inside its sealed `meta` (never in the envelope or any clear field), all values strings:
- `thumb`: base64 of a JPEG, HEIC or WebP preview, longest side ≤ 256 px, ≤ 16 384 bytes before base64 (writers: Mac JPEG on white, Android WebP lossy); `thumbMime`: its MIME type.
- `bytes`: the size of the picture in bytes (an upper bound when the sender re-encodes it to fit the 8 MB blob cap); `w` / `h`: its pixel size.
- A single-file `files` record carries only `bytes` (never a thumbnail).

Readers treat all of them as optional (older records have none) and never show or index them as text. A device that has the record but not the blob shows the thumbnail with a cloud badge. The thumbnail counts against the account's 50 MB record budget (~22 KB of base64 per image record).

**Source in `meta` (T33).** Where a clip was copied, inside the sealed `meta`, all optional strings: `src` (a web page without fragment, login or tracking query, or a `file://` URL), `srcLabel` (readable: "github.com › apple/swift › PR #123") and `srcTitle` (the window title, ≤ 200 characters). Never on a sensitive clip.
- A sender may hold them back: by default the Mac never sends `srcTitle`, nor a `file://` `src` with its label, and rebuilds `srcLabel` from the URL alone. So the same version of a clip can carry less elsewhere than on the Mac that made it.
- Before merging, the Mac puts its own values of these three keys back into the incoming record (unless either side is deleted). Without that a held-back title would count as a difference and be pushed back and forth, or be lost to an edit made elsewhere. Devices that hold nothing back (Android) merge `meta` whole, as below: they keep and re-send the keys they receive.

**Downloading (T14).** Receivers apply and push records first; blob downloads run beside sync, never inside it (Mac: at most 3 at once, Android: 2; never two for the same id), so text is never held up by a picture. Fresh clips (used in the last 2 min) go first. A 404 is retried with a growing delay (Mac: 30 s doubling to 1 h). Policy: download on its own when `meta.bytes` ≤ 2 MB, the network is not metered (Mac: also not Low Data Mode), or the clip is fresh; a record without `meta.bytes` downloads as before. The rest download when the user pastes or asks.

Sealed record = base64( nonce(12) ‖ AES-256-GCM ciphertext ‖ tag(16) ), key `encKey`, AAD = UTF-8 bytes of the clip `id` (the relay can't move a record to another id).

**Padding (T41).** So that a pushed clip's size says little to Apple, a sender may add spaces to the end of the plaintext JSON before sealing: up to 740, 1508 or 2276 bytes, whichever comes first, so the sealed text is exactly 1024, 2048 or 3072 characters. Longer records aren't padded. A sender pads **every** record of that size, not just the ones it sends to an iPhone, or the relay would see which ones those are. Readers need nothing: spaces after JSON are JSON. Today the Mac pads (`pack.json`).

## LAN (T49, optional)
Two devices of one account on the same Wi-Fi may hand over **blob bytes** (**Image and file blobs**) directly. Records, their order and the merge stay on the relay, always. Nothing depends on LAN: a receiver races it against the relay. Vectors: `vectors/lan.json`.

- `lanKey = HKDF-SHA256(ikm: the newest epoch's key, salt: empty, info: "kopumi-lan-v1", 32 bytes)`.
- **Discovery**: Bonjour service `_kopumi._tcp`. Instance name = the first 16 hex characters of `HMAC-SHA256(lanKey, "name:" + utcDay)`, `utcDay` = `yyyy-MM-dd` in UTC; it changes at UTC midnight. A browser accepts today's name and those of the day before and after, also with the suffix mDNS adds when a second device of the account uses the same name (`<name> (2)`). No TXT record.
- **Request**: HTTP/1.1, one per connection, headers at most 8 KB, no body: `GET /v1/lan/blob/<clipId>` with `X-Kopumi-Dev` (device id), `X-Kopumi-Ts` (Unix ms), `X-Kopumi-Nonce` (16 random bytes, hex) and `X-Kopumi-Mac` = hex `HMAC-SHA256(lanKey, "GET\n/v1/lan/blob/<clipId>\n<ts>\n<nonce>")`.
- **Reply**, with `Content-Length`: `200` and the sealed blob, sealed exactly as for the relay; `404` not here, deleted or a secret; `401` wrong MAC, `ts` more than 30 s off, or a nonce seen in the last 60 s; `429` over 30 requests a minute from one address, or 2 transfers running; `400` anything else.
- **Race**: the LAN request starts first and the relay's `GET` 150 ms later, or at once when no peer is known or LAN fails. The first blob that **opens** with the account's keys wins and the other is cancelled: a reply nobody in the account sealed counts as a failure.
- A blob that came over LAN may not be on the relay: a receiver doesn't note it as uploaded.
- A device that only receives (**Direction**) serves nothing. Nobody listens on mobile data or an expensive network (a hotspot).
- **Big files** (phase 2). A single copied file over 8 MB and up to 2 000 000 000 bytes never goes to the relay. Its `files` record carries `meta.lanOnly = "true"` and `meta.bytes` (its exact size), and no `file`: its name is the last part of the path in `text`. An app that doesn't know `lanOnly` keeps showing the path, as before, so the record's `v` stays 2. Its device answers `400` if it doesn't know the request.
  - A receiver shows the name, the size and the device it is on, and asks for the bytes only when the user does: `GET /v1/lan/file/<clipId>`, signed like a blob's request with that path. The relay is not asked.
  - `200` with `Content-Type: application/octet-stream`: the file in frames of 1 048 576 bytes (the last one shorter), each `nonce(12) ‖ AES-256-GCM ciphertext ‖ tag(16)` with `encKey` (raw, not base64) and AAD = UTF-8 of `"file:" + clipId + ":" + bytes + ":" + index` (`bytes` as in `meta`, `index` from 0). So `Content-Length = bytes + 28 × frames`; a receiver refuses anything else, and keeps nothing until the last frame has opened.
  - The sender reads the file where it was copied from. `404` if it is gone, has another size or time than when it was copied, or was not copied on this device; if that happens while it sends, it closes the connection before the last frame. `429` while it sends another big file.
- The network sees: that some device runs Kopumi, clip ids, device ids and sizes. Never a name (the Mac's own `.local` host name is macOS's, not Kopumi's), a key or content.

## Order and merge
**Clock.** Every stamp a device writes (`updatedAt`, `pinnedAt`, `lastUsedAt`, …) comes from a hybrid logical clock:
plain Int64 milliseconds (safe as a JS number), `next = max(now, lastSeen + 1)`. Applying a remote record sets
`lastSeen = max(lastSeen, min(its updatedAt, now + 10 min))`: a fast clock elsewhere moves ours at most 10 min ahead.
`lastSeen` survives restarts. An edit of one clip takes `max(next, its updatedAt + 1)`, so the clip's version always
grows (even when it came from a clock hours ahead), and the edited field's stamp is that new version, except a
last use: `max(next, its lastUsedAt + 1)`, enough to win, so a skewed version elsewhere (say a pin from a phone 3 h
ahead) doesn't put this device's last use hours ahead, where it would block auto-copy of every newer clip. A remote
stamp more than 10 min ahead is shown once in Sync settings ("another device's clock is about 3 h ahead").

**Relay order.** The envelope carries `ts` (= `updatedAt`) and `dev` (= the **writer's** device id, not the creator)
in the clear; the relay keeps only the greater `(ts, dev)` of each id. Clients never read `dev`. ponytail: this
leaks edit times to the relay; ids are UUIDv7 and leak creation time anyway.

**Merge** (`merge(local, remote)`, pure, `vectors/merge.json`): a device never replaces a clip whole, it merges
the two versions field by field.
- Content is immutable (`kind, text, meta, contentHash, createdAt, deviceId, derivedFrom`): taken from the live
  side; two different live contents (never expected) from the greater `(updatedAt, contentHash)`.
- `deleted` is absorbing: if either side is deleted, the result is a tombstone (restoring makes a new id). A
  **local-only** tombstone (this device's retention prune) is not a deletion: a remote version brings the clip back.
- `pinned`: the greater `pinnedAt`; on a tie `pinned = true`.
- `title`, `titleAt`, `titleSrc` together: `user` beats `auto`, then the greater `titleAt`, then the greater title.
- `lastUsedAt`, `lastUsedBy`, `sourceApp` together: the greater `lastUsedAt`, then the greater `lastUsedBy`.
- `explicitAt`, `sendTo` together: a send beats none, then the greater `explicitAt`, then a target beats none, then
  the greater `sendTo`. A tombstone keeps them, like the pin stamps.
- `name`, `nameAt` together: the greater `nameAt`, then a name beats none, then the greater name. `template`, `templateAt`
  together: the greater `templateAt`, on a tie `template = true`. A tombstone keeps the stamps.
- Unknown fields: whole from the side with the greater `updatedAt` (a tie keeps the local ones); `v` = the max,
  kept even when nothing else changed. ponytail: a concurrent edit here (say a touch) wins over a newer app's edit
  of its own fields it hasn't seen yet; give those fields their own stamps in that version if it matters.
- Strings compare by Unicode code point (= UTF-8 bytes), never UTF-16 units or locale order.
- `updatedAt` = the greater one. If the result differs from the remote record in any field but `v` and
  `updatedAt`, it is restamped (`max(next, updatedAt + 1)`) and pushed: the relay may hold the "wrong" whole
  record, and the restamped merge supersedes it. Both devices compute the same merge, so this settles within
  two exchanges (the fuzz vectors check it). Local-only columns (OCR, embeddings, expiry, the secret flag) never
  make a record differ.
- A secret here is stored with a synthetic title that never syncs, so its title doesn't take part; nor do its name and template flag, which a secret never has.

**Same content on two devices** (`contentHash` is unique per device): when a live merged clip has the same `contentHash` as a different live local clip, the clip with the **smaller id** stays; the other one is tombstoned with `updatedAt = max(next, its updatedAt + 1)` and pushed. Both devices reach the same result. The clip that stays takes over the other's `explicitAt` and `sendTo` if they are the later send (T38, same order as the merge), and likewise its `name` and `template` flag if set later, each with the pin if that is later too (T47). It is then restamped, before the tombstone, and pushed too; a secret never does.

## Push to iPhones (T41)
iOS closes a background app's socket, so a clip sent to an iPhone on purpose goes through Apple's push service (APNs). The relay holds the APNs key; the clip in a push is the same sealed record, opened on the iPhone by a notification extension. Without a key the relay works as before and `/notify` answers `queued`.

- **Token**: the iPhone sends its APNs token (hex) with `PUT /devices/<its own devId>/push` after the user allowed notifications, and again whenever the app opens. `env` is `sandbox` for debug builds. `silent` (default false) asks for silent pushes. `DELETE` when notifications are turned off. One phone, one row: the same token under another account or device id is removed. Removing the device or wiping the account removes it too.
- **Send**: push the record first, then `POST /notify {"to": <devId>, "seq", "id", "data"}`. `data` is the sealed record exactly as pushed, or left out when it is longer than 3072 characters. The relay sends it on only if it equals what it stores under `id`, and always with the `seq` it has stored.
- **Payload**: `{"aps": {"alert": {"title": "Kopumi", "body": "New clip"}, "mutable-content": 1, "category": "KOPUMI_CLIP", "sound": "default", "thread-id": <sender devId>}, "k": {"seq", "id", "d"?}}`, `apns-collapse-id` = the sender's devId (a newer send replaces the older alert). Without `d` the extension asks `GET /records?since=<seq-1>&limit=1`. It merges the record like any pull but leaves the cursor alone, then writes the real title and text; if anything fails, the alert only says which device a clip came from.
- **Answer**: `delivered` = Apple took it (not: the phone showed it), `queued` = it is in the mailbox and comes with the next sync (`reason` says why no push went), `token-dead` = Apple no longer knows the token; it is forgotten until the app opens again. At most 6 a minute per account, then `429`.
- **Silent pushes**: after an accepted push, devices that asked for it and have no open socket get `{"aps": {"content-available": 1}}`, at most one per 15 minutes each. iOS may drop them: never rely on them.
- Apple sees: which phone, when, the relay's topic, the sender's devId, the record's id and seq, and the padded size. Never a clip or a key.

## HTTP API
All requests carry `Authorization: Bearer <deviceToken>` (or the shared `authToken`, see **Devices**); only an invite's `join` needs none. The first **write** (POST records, PUT limits, POST devices) to an unknown `accountId` claims it (stores the token's hash); a PUT blob or a read of an unknown account changes nothing (GET records → empty, others → `404`). Later requests with a different token get `401`. An account claimed but never written to is released after 24 h, unless a device registered.

| Method | Path | Body / query | Response |
|---|---|---|---|
| POST | `/v1/a/<accountId>/records` | `{"records":[{"id","ts","dev","data","ep"}],"after"?}` (≤ 500) | `{"seq":N,"accepted":k}`; `409 {"error":"behind"}` when the account's `seq` is below `after` |
| GET | `/v1/a/<accountId>/records?since=S&limit=L` | L ≤ 500 | `{"records":[{"seq","id","ts","dev","data","ep"}],"seq":maxReturnedOrS,"more":bool,"ep":N}`; an unknown account adds `"account":false` |
| GET | `/v1/a/<accountId>/ws` | WebSocket upgrade | server sends `{"seq":N}` after every accepted push, with the record itself when it can (**Inline record**), `{"join":<inviteId>}` when a device asks to join |
| PUT | `/v1/a/<accountId>/blobs/<clipId>` | sealed blob, `text/plain` (≤ 12 MB) | `204` |
| GET | `/v1/a/<accountId>/blobs/<clipId>` | — | `200` sealed blob, or `404` |
| DELETE | `/v1/a/<accountId>/blobs/<clipId>` | — | `204` (sent when the clip is deleted) |
| GET | `/v1/a/<accountId>/limits` | — | `{"used","maxBytes","onFull","cap"}`: record bytes stored, the account's budget, `"reject"` or `"dropOldest"`, the relay's ceiling |
| PUT | `/v1/a/<accountId>/limits` | `{"maxBytes":N,"onFull":"reject"\|"dropOldest"}` (N = 0: the relay's ceiling) | as GET |
| GET | `/v1/a/<accountId>/usage` | — | `{"records":{"bytes","limit"},"blobs":{"bytes","limit","ttlDays"},"tier":"free"}`: sealed bytes stored, the account's own record budget (`limits`), the relay's blob budget. An older relay answers `404`: show no usage. Shared cases: `vectors/usage.json` |
| GET | `/v1/a/<accountId>/devices` | — | `{"ep":N,"devices":[{"devId","name","platform","pub","lastSeen","gone","legacy"}]}`; `lastSeen` is written at most once a minute |
| POST | `/v1/a/<accountId>/devices` | `{"devId","tokenHash","pub","name","platform"}` | `200`; `410` if that device was removed |
| DELETE | `/v1/a/<accountId>/devices/<devId>` | `devId` or `legacy` | `204` |
| PUT, DELETE | `/v1/a/<accountId>/devices/<devId>/push` | `{"token","env":"sandbox"\|"production","silent":bool?}` | `200`; `204`; `403` if it isn't the caller's own device |
| POST | `/v1/a/<accountId>/notify` | `{"to","seq","id","data"?}` | `{"state":"delivered"\|"queued"\|"token-dead","reason"?}`; `404` no such device or record; `429` over 6 a minute |
| POST | `/v1/a/<accountId>/invites` | `{"id":<inviteId>}` | `{"ttl":ms}`; `429` when 5 are open |
| GET, DELETE | `/v1/a/<accountId>/invites/<inviteId>` | — | `{"joined":false}`, or `true` with the join's fields; `204` |
| POST | `/v1/a/<accountId>/invites/<inviteId>/join` | see **Invites**, no token | `200`; `404` no such invite, `409` used, `429` over 20 wrong invite ids a minute per account, or 20 joins a minute of one open invite |
| POST | `/v1/a/<accountId>/invites/<inviteId>/accept` | `{"wrapped","ep"}` | `200`; `409` nobody joined, or an old epoch |
| GET | `/v1/a/<accountId>/invites/<inviteId>/key` | the joiner's token | `200 {"wrapped"}`, `202` waiting, `404` declined, expired or used |
| GET | `/v1/a/<accountId>/epochs?since=E` | — | `{"ep":N,"keys":[{"ep","pub","wrapped"}]}`: this device's |
| POST | `/v1/a/<accountId>/epochs` | see **Key epochs** | `{"ep":N}`; `409` |
| DELETE | `/v1/a/<accountId>` | — | `204`; wipes the account (used by "unpair all"). Later requests with its token get `410`, so unpaired devices can tell (others get `401`) |

HEAD works like GET. Errors: `400` malformed (a bad record in a batch: `{"error","id"}` names it, so a client can skip just that one), `401`/`410` auth (`410` says `removed` or `unpaired`), `403` relay full, `413` too big or account full, `429` too many uploads at once (retry later).

Limits: `data` is 1 to 400 000 chars of standard base64, and a record counts as at least 256 bytes of the budget; a body ≤ 10 MB; per account 50 MB of records and 150 MB of blobs (separate, so pictures never block text). When blobs are full the oldest are dropped; they also expire after 7 days. A replacement that is smaller (a tombstone) is always accepted, so a full account can free space. A device may lower the record budget (`PUT limits`, capped at the relay's; the last one set wins). When it is full, `reject` answers `413`; `dropOldest` deletes the account's least recently written records (and their blobs) to make room, never ones in the same batch, and trims at once when the budget is lowered. Devices that already pulled a dropped record keep it; a device paired later never sees it. Every accepted write gets a new `seq`, so `since=` returns each id at most once, at its latest version. `since`/`limit` must be integers (else `400`); a `since` past the account's `seq` gets `{"records":[],"seq":<account seq>}`.

Clients: a record whose sealed `data` is over the limit stays on its device (never retried); batches stay under the body limit. A pull reply whose `seq` is **below** the requested `since` means the relay lost data: reset the cursor to 0, pull everything, and push everything again (pictures too).

## Client loop
1. Pull `since=<cursor>` until `more=false`; apply each record (decrypt, merge, collision rule); save cursor.
2. Push local changes (dirty, non-sensitive) in batches of ≤ 200; clear dirty for rows that didn't change meanwhile.
3. Keep the WebSocket open while the app is in use; on `{"seq":N}` with N > cursor, run the loop. Also run on launch, on local change (debounced 1 s), and periodically.
4. Failures: `401`/`410` (unpaired, or this device removed) and `413` on POST records (account full) stop sync, socket included, until the user taps Sync Now, pairs again, or restarts the app. `413` on a blob PUT skips that blob for good. `400` naming an id skips that record. Anything else (`429`, `5xx`, network) backs off 2 s doubling to 5 min, ±30% jitter; a new local clip, a live hint, wake or a network change retries at once.

**Inline record (T43)**: after it has stored a push, the relay may add the record to the hint: `{"seq":N,"rec":{"seq":N,"id","ts","dev","data"}}`, the fields as stored. Only when the push had exactly one accepted record and its `data` is at most 16 384 characters; a socket with unsent data gets the bare hint. It only saves a round trip: clients may ignore `rec` and pull, as older ones do. A client applies it without a pull only if all of these hold (`vectors/inline.json`):
- `rec.seq` is its cursor + 1, no sync is running, and the last sync succeeded;
- it doesn't only send (**Direction**);
- `data` opens and holds the record `id`.

Then it merges the record as a live pull would and saves the cursor. Its own write (`dev` is this device) is not applied: the cursor moves past it if the clip here is at least as new as `ts`. Anything else is a plain hint: pull.

**Push first (T43)**: a run that a new copy started pushes before it pulls if that copy is all that waits: one clip, made here in the last 10 s, neither a picture nor a file. Every other run pulls first, so that changes made elsewhere are merged before anything goes up. Two more conditions, because a relay that lost its data must be noticed before anything is written to it (a write would claim the account with this device's token, or raise `seq` past the cursor and hide the loss): the live socket is connected, and the push carries `after`, its cursor, which must be above 0. On any refusal the run goes on as usual: pull, then push without `after`.

**Direction (T39)** is a setting of one device; the relay doesn't know about it. *Only send*: a pull asks for the account's state (`limit=1`), but applies nothing and keeps its cursor, so switching back catches up. *Only receive*: nothing is pushed; changes wait.

Only a real, fresh copy takes over another device's clipboard (T11, `shouldApply`): a merged clip whose `lastUsedBy` is another device, used after this device's own last copy, between 10 min ahead (the clock-skew cap) and 2 min ago, **and** pulled live: by a run that a WS `{"seq"}` hint started less than 10 s before it (on Android also the first run after the screen turns on or Kopumi/its keyboard opens). A wake, launch or periodic catch-up only adds to history. So a pin or title change elsewhere never echoes a clip back, and a clip made here and copied again elsewhere does arrive. Images with `sourceApp` `Screenshot`, `Saved image` (Android) or `com.apple.screenshot.launcher` (Mac screenshot files) stay in history, and so do templates (T47).

**Explicit send (T38, `explicitPick`, the Mac only so far).** A clip the user sent on purpose goes on the Mac's
pasteboard by its own rule, checked before `shouldApply` and also after a catch-up: the pulled clip with the greatest
`explicitAt` that is greater than the last one applied here (one-shot, kept across restarts: an edit, a pin or a re-pull
never applies it again), between 10 min ahead and 2 min ago, whose `sendTo` is null or this device, live, a text or an
image (never `files`), and not a secret here. If something was copied on this Mac in the last 10 s it is not written:
the user is told it is in history, and it counts as applied. With "Only show in Kopumi" it is only announced too. A
fresh send this Mac refuses (a secret here, or meant for another device) isn't taken by `shouldApply` either.
Every other pull keeps the rule above. The sender stamps `max(now, its explicitAt + 1)`, never on a secret. If a pull
brings a deletion of a clip whose latest send it hasn't pushed yet, it keeps the content under a new id, as if it was
copied after the deletion.

Echo suppression: each app remembers its last 8 clipboard writes (content hash, record id, time). A copy whose hash (Android: `"u:"+uri` for a picture) or Mac `com.kopumi.remote` record id matches one written less than 10 s ago is our own write coming back (e.g. through a pasteboard rewriter): it is not captured, restamped or pushed. A deliberate re-copy of the same text within 10 s is swallowed too. The Mac also tags its writes `org.nspasteboard.source` = `com.daliys.kopumi`, never `com.apple.is-remote-clipboard`.

## Test vectors
All in `vectors/`, Node scripts with no deps, byte-identical on every run (the Mac CI regenerates them and fails on any diff). Mac (`Kopumi --check`) and Android (JVM unit tests) both run all of them; neither runs JS.
- `hash.json`, `crypto.json`, `classify.json`: content hashes, keys/sealing/pairing link, the classifier. `pack.json`: the push batch rule (sealed sizes in, which records go in the batch and which stay local as too big), the padding (`pad`: plaintext bytes before and after, sealed characters) and one padded record, sealed with `crypto.json`'s key, that every reader must open. All from `gen-vectors.mjs`.
- `invite.json` (T39): one invite from both ends (link, invite id, MAC, wrap key, the sealed key) and one key epoch with a record sealed by it.
- `lan.json` (T49): the LAN key, the service name of a day and the MAC of one request, from `gen-vectors.mjs`.
- `sync-scenarios.json`: named merge/prune/upload scenarios. Their expectations are **hand-written** in `gen-vectors.mjs`, and the reference model `model.mjs` (this file made executable) must agree with each one, or generation fails.
- `sync-fuzz.json`: 200 seeded random op sequences over two devices from `gen-fuzz.mjs`, each ending with two full exchanges; the expected states are computed by `model.mjs`, and generation fails unless both devices then have nothing to push and hold the same clips.
- `freshness.json` (T11): the constants (`freshMs`, `futureMs`, `liveMs`, `echoMs`, `echoRing`, which both apps assert against their own), `pick` cases (`records` as wire JSON, `me`, `after`, `now`, `live` → the expected pick id or null) and `echo` cases (`steps` on an empty ring: `write` {key, id, at}, `probe` {key, id, now, expect}).
- `inline.json` (T43): socket frames with `cursor`, `me` and `running` → `apply`, `pull` or `ignore`. Hand-written.
- `merge.json`: the pure merge (`merge(local, remote)`) on wire JSON: hand-written cases and 200 seeded random pairs, expectations from `model.mjs`. Each case's merged record (compared whole, a missing field = null) and `needsPush` must match; with `commutes`, so must `merge(remote, local)`.

**Rule:** every merge bug that gets fixed becomes a named scenario first. Vectors describe *intended* behaviour. Where today's code is wrong, fix it (if small) or mark the vector `"pending": "<task>"`: runners skip it and print its name. Never freeze a bug as expected output. `"behavior": "current"` marks a rule a later task will change on purpose. When the model and a platform disagree, settle it against this file, fix the wrong side, and add a named scenario.

**Scenario format** (fuzz vectors use the same one):
```json
{"name":"…", "devices":["dev-a","dev-b"], "platforms":["android"], "pending":"T11", "behavior":"current", "note":"…",
 "steps":[{"op":"upsertLocal","on":"dev-b","id":"<uuid>","text":"hello","now":10}, …],
 "exactRows":true,
 "expect":{"dev-a":{"live":["<id>",…],"rows":{"<id>":{"deleted":true,"pinned":false,"text":null,"sensitive":false}},"pending":["<id>"],"blobs":["<id>"]}}}
```
- One fresh in-memory store per device; a step runs on `on` (default: the first device). Every time is an explicit `now`, and every step uses a different `now` (pending records are pushed oldest edit first; equal times would leave their order to SQLite).
- `platforms` (optional) limits a vector to those runners (`mac`, `android`); others skip it and print why.
- Ops: `upsertLocal` {id, text | image (its bytes as a UTF-8 string), expiresAt (Android only), now}: a local copy with that id (an existing clip with the same content keeps its own); sensitive iff the platform classifier says so. `applyRemote` {record (a full record as in **Record**), now, expectChanged}: expectChanged = the merge changed anything here. `saveBlob` {id, data, name}: a downloaded picture/file. `prune` {maxItems, now}. `markAllDirty`. `pendingSync` {expectIds, any order; expectJson: id → fields the pushed record's JSON must hold}. `ackSynced` {ids}: `markSynced` for those pending records. `delete`/`touch` {id, now}, `setPinned` {id, pinned, now}, `setName` {id, name, now} (a name also pins the clip), `setTemplate` {id, template, now} (so does the flag), `clearHistory` {now}: user edits; on a deleted clip they do nothing. `deliver` {from, to, now, expectApplied}: everything pending on `from` is applied on `to` in `pendingSync` order, then marked synced on `from`; `expectApplied` = ids whose apply changed something, sorted; `expectPick` (with `pickAfter`, default 0, and `live`, default true) = the id the receiver would put on its clipboard (remotePick / clipboardPick on the merged records, with the receiver as "me"), or null.
- `expect` per device: `live` = live clip ids in display order (pinned first, then `lastUsedAt` descending); `rows` = fields per id (only the listed fields are compared; `kind`, `deleted`, `pinned`, `pinnedAt`, `text`, `title`, `titleSrc`, `sensitive`, `updatedAt`, `lastUsedAt`, `lastUsedBy`, `deviceId`, `name`, `template`); `pending` = what `pendingSync` would push, sorted; `blobs` = ids with a picture/file stored, sorted. `exactRows`: the store holds exactly the ids in `rows`, no others.

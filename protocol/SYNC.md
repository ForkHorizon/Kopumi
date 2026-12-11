# Kopumi sync protocol v1

> **Canonical copy:** `KopumiMacOs/protocol/`. Edit it only there, then run `KopumiMacOs/scripts/sync-protocol.sh`: it rewrites `PROTOCOL.sha256` and copies the folder byte for byte to `KopumiAndroind/protocol/` and `KopumiWeb/protocol/`. Each repo's CI runs `node protocol/check-hash.mjs` and fails if its copy differs.

Every device (Mac, Android) talks only to the **relay**: an HTTPS + WebSocket mailbox that stores encrypted records. Devices never need to reach each other, so any mix of networks works (Wi-Fi, mobile data, different NATs), and a device that was offline catches up when it comes back.

## Keys
- `accountKey`: 32 random bytes, created by the first device. Moves to new devices only inside the pairing link (QR code), never over the network.
- `encKey   = HKDF-SHA256(ikm: accountKey, salt: empty, info: "kopumi-enc-v1",  32 bytes)`
- `authToken = hex(HKDF-SHA256(ikm: accountKey, salt: empty, info: "kopumi-auth-v1", 32 bytes))`
- `accountId`: random lowercase UUID.

The relay sees `accountId`, `sha256(authToken)` and ciphertext. It can't derive either key.

## Pairing link
```
kopumi://pair?r=<relay base URL, percent-encoded>&a=<accountId>&k=<base64url(accountKey), no padding>
```
Shown as a QR code (and copyable text). Any paired device can show it.

## Record
Plaintext = UTF-8 JSON of one clip (field order doesn't matter, unknown fields are ignored):
```json
{"v":1,"id":"<uuidv7>","createdAt":0,"updatedAt":0,"lastUsedAt":0,"deviceId":"<uuidv7>",
 "kind":"text","sourceApp":null,"text":"…","title":null,"meta":null,"contentHash":"text:<sha256 hex>",
 "pinned":false,"derivedFrom":null,"deleted":false}
```
- Times are Unix milliseconds. `meta` is a JSON-object string (as stored) or null.
- `contentHash` = `<prefix>:` + lowercase hex SHA-256 of the raw UTF-8 bytes, no normalization. Prefixes: `text`, `files`, `image`. Tombstones: `deleted:<id>`.
- Tombstone (`deleted: true`): `text`, `title`, `meta` are null.
- Never sent: sensitive clips, embeddings, OCR text, rich-text blobs. Images send their picture as a separate blob (below).
- A receiver runs its own secret classifier on incoming text and stores matches as sensitive (never indexed, never pushed back). Once a clip is sensitive it stays so. Its tombstone still goes out when the clip came from another device (it holds no content).

## Image and file blobs
The picture of an `image` clip, or the contents of a single copied file (`files` clip whose `meta` has `"file": "<name>"`, up to 8 MB), travels next to its record: `PUT /v1/a/{accountId}/blobs/{clipId}` (body: sealed text, `Content-Type: text/plain`) → `204`; `GET` the same path → `200` sealed text, or `404` if not there (yet, or expired). Sealed like a record but with AAD = UTF-8 of `"blob:" + clipId`; plaintext = `<mime>\n<image bytes>` (e.g. `image/png`). The device that captured the image uploads it once, before pushing the record; receivers download contents they don't have for such clips from other devices (a file is saved under its `meta.file` name) (created in the last 7 days). Max ~8 MB of image (bigger ones are re-encoded as JPEG or skipped). The relay keeps blobs 7 days in their own per-account budget (oldest dropped first when full); a failed upload or download is retried later and never stops the records from syncing.

Sealed record = base64( nonce(12) ‖ AES-256-GCM ciphertext ‖ tag(16) ), key `encKey`, AAD = UTF-8 bytes of the clip `id` (the relay can't move a record to another id).

## Order (last writer wins)
A version is `(updatedAt, deviceId)`, compared lexicographically. The relay and every device keep only the greater version of each id. The envelope carries `ts` (= updatedAt) and `dev` (= deviceId) in the clear so the relay can enforce this. ponytail: this leaks edit times to the relay; ids are UUIDv7 and leak creation time anyway.

**Same content on two devices** (`contentHash` is unique per device): when a live remote clip has the same `contentHash` as a different live local clip, the clip with the **smaller id** stays; the other one is tombstoned with `updatedAt = max(now, its updatedAt + 1)` and pushed. Both devices reach the same result.

## HTTP API
All requests carry `Authorization: Bearer <authToken>`. The first **write** (POST records, PUT blob, PUT limits) to an unknown `accountId` claims it (stores `sha256(authToken)`); reads of an unknown account change nothing (GET records → empty, others → `404`). Later requests with a different token get `401`. An account claimed but never written to is released after 24 h.

| Method | Path | Body / query | Response |
|---|---|---|---|
| POST | `/v1/a/<accountId>/records` | `{"records":[{"id","ts","dev","data"}]}` (≤ 500) | `{"seq":N,"accepted":k}` |
| GET | `/v1/a/<accountId>/records?since=S&limit=L` | L ≤ 500 | `{"records":[{"seq","id","ts","dev","data"}],"seq":maxReturnedOrS,"more":bool}` |
| GET | `/v1/a/<accountId>/ws` | WebSocket upgrade | server sends `{"seq":N}` after every accepted push |
| PUT | `/v1/a/<accountId>/blobs/<clipId>` | sealed blob, `text/plain` (≤ 12 MB) | `204` |
| GET | `/v1/a/<accountId>/blobs/<clipId>` | — | `200` sealed blob, or `404` |
| DELETE | `/v1/a/<accountId>/blobs/<clipId>` | — | `204` (sent when the clip is deleted) |
| GET | `/v1/a/<accountId>/limits` | — | `{"used","maxBytes","onFull","cap"}`: record bytes stored, the account's budget, `"reject"` or `"dropOldest"`, the relay's ceiling |
| PUT | `/v1/a/<accountId>/limits` | `{"maxBytes":N,"onFull":"reject"\|"dropOldest"}` (N = 0: the relay's ceiling) | as GET |
| DELETE | `/v1/a/<accountId>` | — | `204`; wipes the account (used by "unpair all"). Later requests with its token get `410`, so unpaired devices can tell (others get `401`) |

HEAD works like GET. Errors: `400` malformed (a bad record in a batch: `{"error","id"}` names it, so a client can skip just that one), `401`/`410` auth, `403` relay full, `413` too big or account full, `429` too many uploads at once (retry later).

Limits: `data` ≤ 400 000 chars of standard base64; a body ≤ 10 MB; per account 50 MB of records and 150 MB of blobs (separate, so pictures never block text). When blobs are full the oldest are dropped; they also expire after 7 days. A replacement that is smaller (a tombstone) is always accepted, so a full account can free space. A device may lower the record budget (`PUT limits`, capped at the relay's; the last one set wins). When it is full, `reject` answers `413`; `dropOldest` deletes the account's least recently written records (and their blobs) to make room, never ones in the same batch, and trims at once when the budget is lowered. Devices that already pulled a dropped record keep it; a device paired later never sees it. Every accepted write gets a new `seq`, so `since=` returns each id at most once, at its latest version. `since`/`limit` must be integers (else `400`); a `since` past the account's `seq` gets `{"records":[],"seq":<account seq>}`.

Clients: a record whose sealed `data` is over the limit stays on its device (never retried); batches stay under the body limit. A pull reply whose `seq` is **below** the requested `since` means the relay lost data: reset the cursor to 0, pull everything, and push everything again (pictures too).

## Client loop
1. Pull `since=<cursor>` until `more=false`; apply each record (decrypt, last-writer-wins, collision rule); save cursor.
2. Push local changes (dirty, non-sensitive) in batches of ≤ 200; clear dirty for rows that didn't change meanwhile.
3. Keep the WebSocket open while the app is in use; on `{"seq":N}` with N > cursor, run the loop. Also run on launch, on local change (debounced 1 s), and periodically.
4. Failures: `401`/`410` (unpaired) and `413` on POST records (account full) stop sync, socket included, until the user taps Sync Now, pairs again, or restarts the app. `413` on a blob PUT skips that blob for good. `400` naming an id skips that record. Anything else (`429`, `5xx`, network) backs off 2 s doubling to 5 min, ±30% jitter; a new local clip, a live hint, wake or a network change retries at once.

Only a real copy takes over another device's clipboard: images with `sourceApp` `Screenshot`, `Saved image` (Android) or `com.apple.screenshot.launcher` (Mac screenshot files) stay in history.

## Test vectors
All in `vectors/`, Node scripts with no deps, byte-identical on every run (the Mac CI regenerates them and fails on any diff). Mac (`Kopumi --check`) and Android (JVM unit tests) both run all of them; neither runs JS.
- `hash.json`, `crypto.json`, `classify.json`: content hashes, keys/sealing/pairing link, the classifier. `pack.json`: the push batch rule (sealed sizes in, which records go in the batch and which stay local as too big). All from `gen-vectors.mjs`.
- `sync-scenarios.json`: named merge/prune/upload scenarios. Their expectations are **hand-written** in `gen-vectors.mjs`, and the reference model `model.mjs` (this file made executable) must agree with each one, or generation fails.
- `sync-fuzz.json`: 200 seeded random op sequences over two devices from `gen-fuzz.mjs`; the expected states are computed by `model.mjs`.

**Rule:** every merge bug that gets fixed becomes a named scenario first. Vectors describe *intended* behaviour. Where today's code is wrong, fix it (if small) or mark the vector `"pending": "<task>"`: runners skip it and print its name. Never freeze a bug as expected output. `"behavior": "current"` marks a rule a later task will change on purpose. When the model and a platform disagree, settle it against this file, fix the wrong side, and add a named scenario.

**Scenario format** (fuzz vectors use the same one):
```json
{"name":"…", "devices":["dev-a","dev-b"], "platforms":["android"], "pending":"T10", "behavior":"current", "note":"…",
 "steps":[{"op":"upsertLocal","on":"dev-b","id":"<uuid>","text":"hello","now":10}, …],
 "exactRows":true,
 "expect":{"dev-a":{"live":["<id>",…],"rows":{"<id>":{"deleted":true,"pinned":false,"text":null,"sensitive":false}},"pending":["<id>"],"blobs":["<id>"]}}}
```
- One fresh in-memory store per device; a step runs on `on` (default: the first device). Every time is an explicit `now`, and every step uses a different `now` (pending records are pushed oldest edit first; equal times would leave their order to SQLite).
- `platforms` (optional) limits a vector to those runners (`mac`, `android`); others skip it and print why.
- Ops: `upsertLocal` {id, text | image (its bytes as a UTF-8 string), expiresAt (Android only), now}: a local copy with that id (an existing clip with the same content keeps its own); sensitive iff the platform classifier says so. `applyRemote` {record (a full record as in **Record**), now, expectChanged}. `saveBlob` {id, data, name}: a downloaded picture/file. `prune` {maxItems, now}. `markAllDirty`. `pendingSync` {expectIds, any order}. `ackSynced` {ids}: `markSynced` for those pending records. `delete`/`touch` {id, now}, `setPinned` {id, pinned, now}, `clearHistory` {now}: user edits; on a deleted clip they do nothing. `deliver` {from, to, now, expectApplied}: everything pending on `from` is applied on `to` in `pendingSync` order, then marked synced on `from`; `expectApplied` = ids whose apply returned true, sorted.
- `expect` per device: `live` = live clip ids in display order (pinned first, then `lastUsedAt` descending); `rows` = fields per id (only the listed fields are compared; `kind`, `deleted`, `pinned`, `text`, `sensitive`, `updatedAt`, `lastUsedAt`, `deviceId`); `pending` = what `pendingSync` would push, sorted; `blobs` = ids with a picture/file stored, sorted. `exactRows`: the store holds exactly the ids in `rows`, no others.

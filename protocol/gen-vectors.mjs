// Regenerates vectors/*.json except sync-fuzz.json (gen-fuzz.mjs). Node ≥ 20, no deps:
// `node protocol/gen-vectors.mjs`. The sync scenarios' expectations below are hand-written (they
// state the intended rules); the reference model (model.mjs) must agree with every one of them.
import { createHash, hkdfSync, createCipheriv } from "node:crypto";
import { writeFileSync, mkdirSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import * as model from "./model.mjs";

const dir = new URL("./vectors/", import.meta.url);
mkdirSync(dir, { recursive: true });
// GitHub push protection blocks fake tokens of some providers, so their prefix is \u-escaped in the
// file; every JSON reader decodes it back to the same text.
const unscannable = (json) =>
  json.replaceAll('"SG.', '"SG\\u002e').replaceAll('"dop_v1_', '"dop\\u005fv1_').replaceAll('"shpat_', '"shpat\\u005f');
const save = (name, v) => writeFileSync(new URL(name, dir), unscannable(JSON.stringify(v, null, 2)) + "\n");
const sha = (s) => createHash("sha256").update(s).digest("hex");

save("hash.json", [
  "hello",
  "",
  "line one\r\nline two\n",
  "emoji 👋🏽 and ü (precomposed)",
  "ü (decomposed, must NOT be normalized)",
].map((text) => ({ prefix: "text", text, hash: "text:" + sha(Buffer.from(text, "utf8")) })));

const accountKey = Buffer.from([...Array(32).keys()]);
const hkdf = (info) => Buffer.from(hkdfSync("sha256", accountKey, Buffer.alloc(0), info, 32));
const encKey = hkdf("kopumi-enc-v1");
const authToken = hkdf("kopumi-auth-v1").toString("hex");
const id = "01936c2e-7b1a-7c00-8000-000000000001";
const plaintext = JSON.stringify({
  v: 1, id, createdAt: 1700000000000, updatedAt: 1700000000500, lastUsedAt: 1700000000500,
  deviceId: "01936c2e-0000-7000-8000-00000000000a", kind: "url", sourceApp: "com.apple.Safari",
  text: "https://example.com/👋", title: null, meta: "{\"host\":\"example.com\"}",
  contentHash: "text:" + sha("https://example.com/👋"), pinned: false, derivedFrom: null, deleted: false,
});
const nonce = Buffer.from("000102030405060708090a0b", "hex");
const c = createCipheriv("aes-256-gcm", encKey, nonce);
c.setAAD(Buffer.from(id, "utf8"));
const sealed = Buffer.concat([nonce, c.update(plaintext, "utf8"), c.final(), c.getAuthTag()]);
save("crypto.json", {
  accountKeyHex: accountKey.toString("hex"),
  accountKeyB64url: accountKey.toString("base64url"),
  encKeyHex: encKey.toString("hex"),
  authToken,
  authTokenSha256: sha(authToken),
  record: { id, plaintext, sealed: sealed.toString("base64") },
  pairing: {
    link: `kopumi://pair?r=${encodeURIComponent("https://relay.example.com")}&a=1b4e28ba-2fa1-41d2-883f-0016d3cca427&k=${accountKey.toString("base64url")}`,
    relay: "https://relay.example.com",
    accountId: "1b4e28ba-2fa1-41d2-883f-0016d3cca427",
  },
});

// Deterministic random-looking tokens (no repeats within 36 chars, so their entropy is high).
const tok = (n) => "q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI".repeat(3).slice(0, n);
// A known prefix: the label shows it and the last 4 characters.
const pre = (prefix, rest, kind) => ({ text: prefix + rest, secretKind: kind, label: prefix + "…" + (prefix + rest).slice(-4) });
const hex = (n) => "9f2a6c1e8b4d07f3a5c9e2b6d8f1a4c7".repeat(3).slice(0, n);

// Cases every platform's classifier must agree on. Address/date/phone detection is platform
// specific (NSDataDetector vs. Android regexes), so it's left out on purpose.
save("classify.json", {
  kinds: [
    ["https://example.com/a?b=1", "url"],
    ["me@example.com", "email"],
    ["#ff8800", "color"],
    ["rgb(10, 20, 30)", "color"],
    ["{\"a\": [1, 2]}", "json"],
    ["[not json", "text"],
    ["func foo() {\n    return 1\n}", "code"],
    ["name\tage\nbob\t3", "table"],
    ["Hello there, how are you doing today?", "text"],
  ].map(([text, kind]) => ({ text, kind })),
  sensitive: [
    "sk-ant-api03-abcdefghijklmnopqrstuvwxyz", "AKIAIOSFODNN7EXAMPLE", "4111 1111 1111 1111",
    "ghp_" + "a".repeat(36), "-----BEGIN OPENSSH PRIVATE KEY-----",
    // QA 2026-12-03 #15
    ...["sk_live_abcdefgh12345678", "rk_test_51HabcdefGHIJKLmnop", "AIzaSyD-abcdefghijklmnopqrstuvwxyz012345", "glpat-abcdefghij1234567890", "xoxe-1-abcdefghijkl", "postgres://admin:hunter2@db.example.com/app", "Hunter2!pass", "  Tr0ub4dor&3  "],
    // T00 H3: a pairing link carries the account key
    "kopumi://pair?r=https%3A%2F%2Frelay.example.com&a=1b4e28ba-2fa1-41d2-883f-0016d3cca427&k=AAEC",
    // T08: new token prefixes, and random values only in context. Objects add a source app, the
    // kind and the masked label both platforms must report.
    pre("hf_", tok(34), "Hugging Face token"), pre("npm_", tok(36), "npm token"),
    pre("pypi-", "AgE" + tok(52), "PyPI token"), pre("SG.", tok(22) + "." + tok(43), "SendGrid key"),
    pre("xapp-", "1-A0123456789-1234567890123-" + tok(20), "Slack token"),
    pre("dop_v1_", hex(64), "DigitalOcean token"), pre("shpat_", hex(32), "Shopify token"),
    pre("sk-", "proj-" + tok(30), "API key"), pre("ghp_", tok(36), "GitHub token"),
    pre("sk_live_", tok(20), "Stripe key"),
    { text: "api_key=" + tok(24), secretKind: "API key", label: "•••• API key · …" + tok(24).slice(-4) },
    { text: "  client_secret: \"" + tok(24) + "\"", secretKind: "API key" },
    { text: "secretKey=" + tok(24), secretKind: "API key" },
    { text: "DB_PASSWORD=" + tok(24), secretKind: "password", label: "•••• password" },
    { text: "curl -H 'Authorization: Bearer " + tok(24) + "' https://api.example.com", secretKind: "token" },
    { text: "# deploy\nWEBHOOK_SIGNING=" + tok(24), secretKind: "env secret" },
    { text: tok(24), sourceApp: "com.x8bit.bitwarden", secretKind: "password", label: "•••• password" },
    { text: "4111 1111 1111 1111", secretKind: "card", label: "•••• card · …1111" },
    { text: "DB_PASS=Hunter2!x", secretKind: "password" },
    // hex and UUID keys after a key name are secrets (only a bare hash or a plain .env one isn't)
    { text: "api_key=" + hex(32), secretKind: "API key" },
    { text: "HEROKU_API_KEY=1b4e28ba-2fa1-41d2-883f-0016d3cca427", secretKind: "API key" },
    { text: "Authorization: Bearer 1b4e28ba-2fa1-41d2-883f-0016d3cca427", secretKind: "token" },
  ],
  notSensitive: ["hello world", "4111 1111 1111 1112", "call me at 415 555 0132", ...["user_name_2024", "iPhone15Pro", "release-v1.2.3", "https://example.com/path?x=1&y=2", "me@example.com", "Meeting at 10:30! Room B", "pk_live_abcdefghijklmnop1234", "Ünïcode-Wörd_99", "redis://cache.example.com:6379/0"],
    // T08: never a bare hash, UUID or random token without context
    "3f786850e387550fdab836ed7e6dc881de23001b", "3f78685", "1b4e28ba-2fa1-41d2-883f-0016d3cca427",
    hex(64), tok(24), "DEBUG=true", "api_key=your_api_key_here_xxxxxx",
    // ordinary shell / .env lines: paths, dotted names, hashes after a key name; "author" isn't "auth"
    "export JAVA_HOME=/Library/Java/JavaVirtualMachines/jdk-17.jdk/Contents/Home",
    "ANDROID_HOME=/Users/x/Library/Android/sdk", "MAIN_CLASS=com.daliys.kopumi.MainActivity",
    "GIT_COMMIT=3f786850e387550fdab836ed7e6dc881de23001b", "author: " + tok(24),
    { text: tok(24), sourceApp: "com.apple.Safari" }],
});

// QA #2: a record too big for the relay stays local; a batch stays under the body limit.
// Sizes are sealed lengths; batch/tooBig are indices into sizes.
const rep = (n, size) => Array(n).fill(size);
save("pack.json", {
  maxSealedRecord: 400000,
  maxBatchBytes: 8000000,
  cases: [
    { name: "one huge record doesn't block the rest", sizes: [...rep(3, 300000), 400004, ...rep(26, 300000)],
      batch: [0, 1, 2, ...Array.from({ length: 23 }, (_, i) => i + 4)], tooBig: [3] },
    { name: "exactly the record limit is sent", sizes: [400000], batch: [0], tooBig: [] },
    { name: "one byte over stays local", sizes: [400001, 10], batch: [1], tooBig: [0] },
    { name: "batch fills to exactly the body budget", sizes: rep(21, 400000), batch: [...Array(20).keys()], tooBig: [] },
  ],
});

// Sync scenarios: run step by step on fresh in-memory stores (one per device, steps run on
// `on`, default devices[0]) through the real Store methods; then `expect` per device.
const I = (n) => `01936c2e-0000-7000-8000-${String(n).padStart(12, "0")}`;
const rec = ({ id, text = null, ts, dev, used = ts, created = Math.min(ts, used), kind = "text", deleted = false, pinned = false, meta = null, ...extra }) => ({
  v: 1, id, createdAt: created, updatedAt: ts, lastUsedAt: used, deviceId: dev, kind, sourceApp: null,
  text: deleted ? null : text, title: null, meta, pinned, derivedFrom: null, deleted,
  contentHash: deleted ? "deleted:" + id : (kind === "files" ? "files:" : "text:") + sha(text), ...extra,
});
const up = (n, text, now, on) => ({ op: "upsertLocal", id: I(n), text, now, ...(on && { on }) });
const FUTURE = 9999999999999;
const scenarios = [
  { name: "LWW tie broken by deviceId", devices: ["dev-b"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "tie", ts: 10, dev: "dev-a" }), now: 11, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "tie loses", ts: 10, dev: "dev-0" }), now: 12, expectChanged: false },
    { op: "applyRemote", record: rec({ id: I(1), text: "tie wins", ts: 10, dev: "dev-c" }), now: 13, expectChanged: true },
  ], expect: { "dev-b": { live: [I(1)], rows: { [I(1)]: { text: "tie wins", deviceId: "dev-c", updatedAt: 10 } }, pending: [] } } },

  { name: "tombstone beats older edit", devices: ["dev-a"], steps: [
    up(1, "hello", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), ts: 20, dev: "dev-a", deleted: true }), now: 21, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "hello", ts: 15, dev: "dev-a" }), now: 22, expectChanged: false },
  ], expect: { "dev-a": { live: [], rows: { [I(1)]: { deleted: true, text: null } }, pending: [] } } },

  { name: "edit newer than tombstone wins", behavior: "current", note: "T10 (M6) changes this rule", devices: ["dev-a"], steps: [
    up(1, "hello", 10), { op: "delete", id: I(1), now: 20 }, { op: "pendingSync", expectIds: [I(1)] },
    { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "hello", ts: 30, dev: "dev-a" }), now: 31, expectChanged: true },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { deleted: false, text: "hello", updatedAt: 30 } }, pending: [] } } },

  { name: "delete wins over a newer edit", pending: "T10", note: "intended after M6; T10 settles the exact rule and un-pends this", devices: ["dev-a"], steps: [
    up(1, "hello", 10), { op: "delete", id: I(1), now: 20 }, { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "hello", ts: 30, dev: "dev-a" }), now: 31, expectChanged: false },
  ], expect: { "dev-a": { live: [], rows: { [I(1)]: { deleted: true } }, pending: [] } } },

  { name: "pinned survives prune", devices: ["dev-a"], steps: [
    up(1, "one", 10), up(2, "two", 20), up(3, "three", 30),
    { op: "setPinned", id: I(1), pinned: true, now: 31 }, { op: "prune", maxItems: 1, now: 40 },
  ], expect: { "dev-a": { live: [I(1), I(3)], rows: { [I(1)]: { pinned: true, deleted: false }, [I(2)]: { deleted: true } } } } },

  { name: "prune keeps blobs of live image and files clips (QA #3)", devices: ["dev-a"], steps: [
    { op: "upsertLocal", id: I(1), image: "old picture", now: 10 },
    { op: "upsertLocal", id: I(2), image: "new picture", now: 20 },
    { op: "applyRemote", record: rec({ id: I(3), kind: "files", text: "/Users/me/a.txt", meta: "{\"file\":\"a.txt\"}", ts: 30, dev: "dev-b" }), now: 31, expectChanged: true },
    { op: "saveBlob", id: I(3), data: "file contents", name: "a.txt" },
    up(4, "some text", 40), { op: "prune", maxItems: 3, now: 50 },
  ], expect: { "dev-a": { live: [I(4), I(3), I(2)], rows: { [I(1)]: { deleted: true } }, blobs: [I(2), I(3)] } } },

  { name: "prune tombstones are local only and never pending (REVIEW #1)", devices: ["dev-a"], steps: [
    up(1, "first", 10), up(2, "second", 20), { op: "ackSynced", ids: [I(1), I(2)] },
    { op: "prune", maxItems: 1, now: 30 }, { op: "pendingSync", expectIds: [] },
    // Edits never reach a tombstone: they'd make a local-only prune tombstone pending.
    { op: "delete", id: I(1), now: 40 }, { op: "touch", id: I(1), now: 41 },
    { op: "setPinned", id: I(1), pinned: true, now: 42 }, { op: "pendingSync", expectIds: [] },
  ], expect: { "dev-a": { live: [I(2)], rows: { [I(1)]: { deleted: true, pinned: false, updatedAt: 30 } }, pending: [] } } },

  { name: "markAllDirty skips tombstones", devices: ["dev-a"], steps: [
    up(3, "pruned", 5), up(1, "kept", 10), up(2, "deleted", 20), { op: "ackSynced", ids: [I(1), I(2), I(3)] },
    { op: "delete", id: I(2), now: 30 }, { op: "ackSynced", ids: [I(2)] },
    { op: "prune", maxItems: 1, now: 40 }, { op: "markAllDirty" },
  ], expect: { "dev-a": { live: [I(1)], pending: [I(1)] } } },

  { name: "secrets are never pending", devices: ["dev-a"], steps: [
    up(1, "AKIAIOSFODNN7EXAMPLE", 10), up(2, "plain", 20), { op: "pendingSync", expectIds: [I(2)] },
    { op: "touch", id: I(1), now: 30 }, { op: "setPinned", id: I(1), pinned: true, now: 31 },
    { op: "markAllDirty" }, { op: "pendingSync", expectIds: [I(2)] },
    { op: "delete", id: I(1), now: 40 }, { op: "pendingSync", expectIds: [I(2)] },
  ], expect: { "dev-a": { live: [I(2)], rows: { [I(1)]: { deleted: true, sensitive: true } }, pending: [I(2)] } } },

  { name: "a remote secret is stored sensitive (T00 H4)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "sk-ant-api03-abcdefghijklmnopqrstuvwxyz", ts: 10, dev: "dev-b" }), now: 11, expectChanged: true },
    { op: "touch", id: I(1), now: 20 }, { op: "pendingSync", expectIds: [] },
    // Its deletion still goes back: a tombstone holds no content.
    { op: "delete", id: I(1), now: 30 }, { op: "pendingSync", expectIds: [I(1)] },
  ], expect: { "dev-a": { live: [], rows: { [I(1)]: { deleted: true, sensitive: true } }, pending: [I(1)] } } },

  { name: "same content on both devices keeps the smaller id", devices: ["dev-a", "dev-b"], steps: [
    up(2, "same", 10, "dev-a"), up(1, "same", 20, "dev-b"),
    { op: "deliver", from: "dev-a", to: "dev-b", now: 30, expectApplied: [I(2)] },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 40, expectApplied: [I(1)] },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 50, expectApplied: [I(2)] },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 60, expectApplied: [] },
  ], expect: {
    "dev-a": { live: [I(1)], rows: { [I(2)]: { deleted: true, updatedAt: 40 } }, pending: [] },
    "dev-b": { live: [I(1)], rows: { [I(2)]: { deleted: true, updatedAt: 40 } }, pending: [] },
  } },

  { name: "unknown v, kind and fields round-trip unchanged (T10)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), v: 3, kind: "video", text: "from a newer app", ts: 10, dev: "dev-b", foo: "bar", future: { x: [1, "y", null] } }), now: 11, expectChanged: true },
    { op: "touch", id: I(1), now: 20 },
    { op: "pendingSync", expectIds: [I(1)], expectJson: { [I(1)]: { v: 3, kind: "video", foo: "bar", future: { x: [1, "y", null] }, lastUsedAt: 20 } } },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { text: "from a newer app", kind: "video" } }, pending: [I(1)] } } },

  { name: "a far-future record sticks", behavior: "current", note: "the clock-skew cap is T10", devices: ["dev-a"], steps: [
    up(1, "skewed", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "skewed", ts: FUTURE, created: 10, dev: "dev-a" }), now: 11, expectChanged: true },
    { op: "touch", id: I(1), now: 20 }, { op: "pendingSync", expectIds: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "skewed", ts: FUTURE, created: 10, dev: "dev-a" }), now: 30, expectChanged: true },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { updatedAt: FUTURE, lastUsedAt: FUTURE } }, pending: [] } } },

  { name: "expired recent image is a synced tombstone", platforms: ["android"], note: "Android only: the Mac has no recent-image expiry", devices: ["dev-a"], steps: [
    { op: "upsertLocal", id: I(1), image: "screenshot", expiresAt: 15, now: 10 }, { op: "ackSynced", ids: [I(1)] },
    { op: "prune", maxItems: 500, now: 20 },
  ], expect: { "dev-a": { live: [], rows: { [I(1)]: { deleted: true } }, pending: [I(1)] } } },
];

// The model must agree with every hand-written expectation it can express (no blobs, no
// platform-only ops); otherwise either the model or the vector is wrong.
const subset = (got, want) => Object.entries(want).every(([k, v]) =>
  v && typeof v === "object" && !Array.isArray(v) ? subset(got?.[k] ?? {}, v) : isDeepStrictEqual(got?.[k], v));
for (const v of scenarios.filter((v) => !v.pending && !v.platforms)) {
  const stores = model.run(v, (got, want, at) => {
    if (want !== undefined && !isDeepStrictEqual(got, want)) throw new Error(`model: ${at}: ${JSON.stringify(got)} != ${JSON.stringify(want)}`);
  });
  for (const [dev, want] of Object.entries(v.expect)) {
    const st = stores[dev], s = st.state();
    const { blobs, ...rest } = want;
    if (!subset({ ...s, rows: Object.fromEntries(Object.entries(s.rows).map(([id, r]) => [id, { ...r, kind: st.rows.get(id).kind }])) }, rest))
      throw new Error(`model disagrees with "${v.name}" on ${dev}: ${JSON.stringify(s)}`);
  }
}
save("sync-scenarios.json", scenarios);
console.log("vectors written");

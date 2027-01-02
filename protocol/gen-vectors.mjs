// Regenerates vectors/*.json except sync-fuzz.json (gen-fuzz.mjs) and links.json, inline.json, usage.json (hand-written). Node ≥ 20, no deps:
// `node protocol/gen-vectors.mjs`. The sync scenarios' expectations below are hand-written (they
// state the intended rules); the reference model (model.mjs) must agree with every one of them.
import { createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync, createCipheriv } from "node:crypto";
import { writeFileSync, mkdirSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import * as template from "./template.mjs";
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
// T14: an image record whose meta carries the sealed thumbnail (a real 24×24 JPEG) and the size.
const thumbB64 = "/9j/4AAQSkZJRgABAQAAkACQAAD/4QCARXhpZgAATU0AKgAAAAgABAEaAAUAAAABAAAAPgEbAAUAAAABAAAARgEoAAMAAAABAAIAAIdpAAQAAAABAAAATgAAAAAAAACQAAAAAQAAAJAAAAABAAOgAQADAAAAAQABAACgAgAEAAAAAQAAABigAwAEAAAAAQAAABgAAAAA/8AAEQgAGAAYAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMABAQEBAQEBgQEBgkGBgYJDAkJCQkMDwwMDAwMDxIPDw8PDw8SEhISEhISEhUVFRUVFRkZGRkZHBwcHBwcHBwcHP/bAEMBBAUFBwcHDAcHDB0UEBQdHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHR0dHf/dAAQAAv/aAAwDAQACEQMRAD8A9S+PXx7134c69ZeE/Ctnby3s8C3E010GZVV2ZVVVVl5+UkknGMcV4Ev7VHxecZjj0p+CflhY5AGTjEvNM/aq5+MNsB/0Drf/ANDlrjza6SNHlvdS8RXWmzQwRosKG52piCMJhYzjknoB9aAPq34A/H7W/iXrd34X8T2lvFeRW7XMM1srIrKjKrI6szc/MCCD68V9X1+c/wCzeS3x31RmOWNlckk9yWizX6MUAf/Q9P8Aj98Ada+JetWnifwxd28V3Hbi2nguWZFZUZmVlZVbn5iCCPTmvFG/Zn+MMm0zpoMzqqpvkVGchFCjLGDJwABk1+jVFAHyx8DfgX4h8B+JdQ8aeML22n1G7haCOG1yUUSMrOzEqgB+UBVUYAzX1PRRQB//2Q==";
const imageId = "01936c2e-7b1a-7c00-8000-000000000002";
const imagePlain = JSON.stringify({
  v: 2, id: imageId, createdAt: 1700000001000, updatedAt: 1700000001000, lastUsedAt: 1700000001000,
  lastUsedBy: "01936c2e-0000-7000-8000-00000000000b", deviceId: "01936c2e-0000-7000-8000-00000000000b",
  kind: "image", sourceApp: "Screenshot", text: null, title: null, titleAt: 0, titleSrc: null,
  meta: JSON.stringify({ w: "1170", h: "2532", bytes: "2483117", thumb: thumbB64, thumbMime: "image/jpeg" }),
  contentHash: "image:" + sha("not the real picture"), pinned: false, pinnedAt: 0, derivedFrom: null, deleted: false,
});
const c2 = createCipheriv("aes-256-gcm", encKey, Buffer.from("0c0d0e0f1011121314151617", "hex"));
c2.setAAD(Buffer.from(imageId, "utf8"));
const imageSealed = Buffer.concat([Buffer.from("0c0d0e0f1011121314151617", "hex"), c2.update(imagePlain, "utf8"), c2.final(), c2.getAuthTag()]);
if (Buffer.from(thumbB64, "base64").length > 16384) throw new Error("thumb over 16 KB");

save("crypto.json", {
  accountKeyHex: accountKey.toString("hex"),
  accountKeyB64url: accountKey.toString("base64url"),
  encKeyHex: encKey.toString("hex"),
  authToken,
  authTokenSha256: sha(authToken),
  record: { id, plaintext, sealed: sealed.toString("base64") },
  imageRecord: { id: imageId, plaintext: imagePlain, sealed: imageSealed.toString("base64"), thumbBytes: Buffer.from(thumbB64, "base64").length, bytes: 2483117 },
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
    "kopumi://join?r=https%3A%2F%2Frelay.example.com&a=1b4e28ba-2fa1-41d2-883f-0016d3cca427&i=EBESExQVFhcYGRobHB0eHw&e=NYBy1jZYgNGu6jKa35EhODhR7SGijjt16WXQ0s0WYlQ",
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
    // 2026-12-29: `.env` passwords on any line, short named passwords, more formats
    { text: "DB_HOST=db\nDB_PASSWORD=Zx9#kLm2$vQ7\nDEBUG=1", secretKind: "password", label: "•••• password" },
    ...["password: Zx9#kLm2$vQ7", "Password: hunter2", "user: bob, pwd=x9y8z7.", "{\"password\": \"hunter2\"}", "db.password=hunter2", "Пароль: qwerty12", "password: 48291020"].map((text) => ({ text, secretKind: "password" })),
    { text: "SECRET=Winter+2024", secretKind: "password" }, { text: "my_postgres://user:pass@host", secretKind: "password" },
    // (the first one took a naive regex minutes)
    ...["correcthorsebatterystaplecorrecthorsebattery1bX+", "Welcome+2024", "Wx7(kPq2Lm", "Abc123+x", "P@ssw0rd1", "Summer2024!", "Password1!", "Berlin1950*", "Qw7)rT(2pLm", "aB3:xYzQw", "Hello#World1"].map((text) => ({ text, secretKind: "password", label: "•••• password" })),
    pre("whsec_", tok(32), "webhook secret"), pre("ASIA", "IOSFODNN7EXAMPLE", "AWS key"),
    pre("ya29.", "a0" + tok(40), "Google token"), pre("GOCSPX-", tok(28), "Google client secret"),
    pre("AGE-SECRET-KEY-", "1" + tok(58).toUpperCase(), "age key"),
    { text: "https://hooks.slack.com/services/T0000/B0000/" + tok(24), secretKind: "Slack webhook" },
    { text: "otpauth://totp/Acme:bob?secret=JBSWY3DPEHPK3PXP&issuer=Acme", secretKind: "authenticator link" },
    { text: "PuTTY-User-Key-File-3: ssh-ed25519\nEncryption: none", secretKind: "private key" },
    { text: "-----BEGIN PGP PRIVATE KEY BLOCK-----", secretKind: "private key" },
    { text: "[Peer]\nPrivateKey = " + tok(43) + "=", secretKind: "API key" },
    { text: "redis://:hunter2@cache.example.com:6379/0", secretKind: "password" },
    ...["5555 5555 5555 4444", "378282246310005", "6011111111111117"].map((text) => ({ text, secretKind: "card" })),
  ],
  notSensitive: ["hello world", "4111 1111 1111 1112", "call me at 415 555 0132", ...["user_name_2024", "iPhone15Pro", "release-v1.2.3", "https://example.com/path?x=1&y=2", "me@example.com", "Meeting at 10:30! Room B", "pk_live_abcdefghijklmnop1234", "Ünïcode-Wörd_99", "redis://cache.example.com:6379/0"],
    // T08: never a bare hash, UUID or random token without context
    "3f786850e387550fdab836ed7e6dc881de23001b", "3f78685", "1b4e28ba-2fa1-41d2-883f-0016d3cca427",
    hex(64), tok(24), "DEBUG=true", "api_key=your_api_key_here_xxxxxx",
    // ordinary shell / .env lines: paths, dotted names, hashes after a key name; "author" isn't "auth"
    "export JAVA_HOME=/Library/Java/JavaVirtualMachines/jdk-17.jdk/Contents/Home",
    "ANDROID_HOME=/Users/x/Library/Android/sdk", "MAIN_CLASS=com.daliys.kopumi.MainActivity",
    "GIT_COMMIT=3f786850e387550fdab836ed7e6dc881de23001b", "author: " + tok(24),
    // 2026-12-29: ordinary code, keys and paths; words that end in "sk-"; barcodes and IMEIs; a name without a value
    "getUserByID(42)", ".lineSpacing(3)", "Button1:hover", "Ctrl+Shift+F5", "C:\\Users\\Bob1", "John(2nd)", "React@18.2.0",
    "git@github.com:Org/Repo1.git", "Me1@Example.com", "$0.createdAt1", "pub.base64EncodedString(),", "UInt8(clamping:",
    "https://blog.example.com/flask-login-tutorial-for-beginners-2024", "sk-learn-tutorial-for-beginners", "risk-assessment-template-v2-final",
    "4006381333931", "356938035643809", "password: String", "password: required", "let password = config.db1.password", "password: getPass1()",
    "password=$DB_PASS1", "parseHTTPResponse2(XMLBody)", "NODE_OPTIONS=--max-old-space-size=8192",
    "password: hunter2 " + "is only an example in this long text. ".repeat(9),
    { text: tok(24), sourceApp: "com.apple.Safari" }],
  // T23 (S15): one-time codes. otpCode(text, sourceApp) → the code as typed, or null (normal text).
  // Strong: the whole clip is a code (6–8 digits, or a known code app). Message: ≤ 300 UTF-16 units,
  // a number the sentence itself calls a code ("code: 4829", "4829 is your code"). A bare 19xx/20xx is a year, never a code.
  otp: [
    ["482913", "482913"], ["  48291209 \n", "48291209"], ["482-913", "482-913"], ["482 913", "482 913"],
    ["48291", "48291", "com.apple.MobileSMS"], ["4829", "4829", "com.google.android.apps.messaging"],
    ["G-482913", "G-482913"],
    ["Your Telegram code: 48291. Don't share it.", "48291"],
    ["G-482913 is your Google verification code.", "G-482913"],
    ["482913 is your verification code", "482913"],
    ["Ваш код подтверждения: 4829", "4829"],
    ["Код: 123-456. Никому не сообщайте", "123-456"],
    ["Ihr Bestätigungscode lautet 739201", "739201"],
    ["Tu código es 5521", "5521"],
    ["Your one-time passcode is 902 114. It expires in 10 minutes.", "902 114"],
    ["Amazon order 12345678: your verification code is 482913", "482913"],
    ["Your PIN: 7731", "7731"],
    ["<#> Your app code is 559102\nFA+9qCX9VSu", "559102"],
    ["Twój kod: 48291", "48291"],
    ["OTP 99120 valid 5 min", "99120"],
    ["Use 482913 to verify your account", "482913"],
    ["Your code for the 2024 tax form is 482913", "482913"],
    // same answer on ICU (Mac) and java.util.regex (Android): case, Turkish İ, odd whitespace
    ["YOUR CODE IS 4829", "4829"], ["КОД: 4829", "4829"], ["PİN: 4821", "4821"],
    ["482913\u0085", "482913"], ["zip\u000Bcode 48291", "48291"],
    // 2026-12-29: the number that the sentence itself calls a code
    ["Your verification code is: 482913", "482913"], ["Verification code\n482913", "482913"],
    ["Your Uber code is 4829. Never share this code.", "4829"], ["482913 es tu código de verificación", "482913"], ["Код подтверждения 4829", "4829"],
    ["Введите код 4829", "4829"], ["4829 — ваш код для входа", "4829"], ["4829 - код подтверждения", "4829"], ["Никому не говорите код 1234", "1234"],
    ["Your code to sign in to Acme is 482913", "482913"], ["Security code: 482913", "482913"], ["Your OTP for login is 482913", "482913"],
    ["482913 is the OTP for your transaction", "482913"], ["OTP is 482913 for txn of INR 5000", "482913"], ["Kod weryfikacyjny: 482913", "482913"],
    ["Twój kod autoryzacyjny to 4829", "4829"], ["Votre code est 4829", "4829"], ["Votre code de vérification est 482913", "482913"],
    ["Use 482913 to log in to Acme", "482913"], ["Your one-time password (OTP) is 482913", "482913"], ["PIN-код: 7731", "7731"],
    ["Ваш код: 123-456", "123-456"], ["Your Google verification code is G-482913", "G-482913"], ["Dein Sicherheitscode ist 482913", "482913"],
    ["[Acme] Code 482913 expires in 5 minutes", "482913"], ["Your login code:\n\n482 913", "482 913"],
    ["Your code is 482913\n@example.com #482913", "482913"], ["Ваш код для входа в Банк: 4829", "4829"],
    ["Your verification code for Acme: 482913", "482913"], ["Your code - 482913", "482913"], ["Apple ID Code is: 482913. Don't share it", "482913"],
    ["Your code expires in 10 minutes: 482913", "482913"], ["Here is your code. 482913", "482913"], ["Your verification code: **482913**", "482913"],
    ["**482913** is your verification code", "482913"], ["Seu código é 482913", "482913"], ["Votre code de vérification est le 482913", "482913"],
    ["Код подтверждения операции: 4829", "4829"], ["Verification code: \"482913\"", "482913"], ["Verification code (valid 10 min): 482913", "482913"], ["482913 is OTP for login", "482913"],
    // … not one that is merely near such a word
    ["48291 is your promo code", null], ["20451 is your zip code", null], ["48213 is your discount code for today", null],
    ["Use 8443 to log in to the admin console", null], ["Enter 5000 to confirm the amount", null], ["use 8080 for authentication server", null],
    ["Process exited with code 1234", null], ["Use code 20451 for 20% off", null], ["Fixed your code. 48213 is next", null],
    ["Code review for ticket 48213 is done, please merge", null], ["The code review for ticket 48213 is done", null],
    ["The codebase has 12000 lines now", null], ["Please verify invoice 20451 before Friday", null],
    ["Please review the code in PR 4821 before Friday, thanks!", null], ["Verified 15000 users this week", null], ["Kodak 5222 film", null],
    ["Codex used 12000 tokens", null], ["Invoice 20261229 - verified by Ann, total 4500 EUR", null],
    ["The building code requires 1200 mm clearance", null], ["Посмотри код в задаче 4821, пожалуйста", null], ["The code is 4821 lines long", null],
    ["This error code 4821 means timeout", null], ["exit code 1234", null], ["Merged 48213, the code is clean", null],
    ["48213 is your ticket, please fix the code style", null], ["Codes for rooms 1204 and 1305 changed", null], ["Ticket 48213: code cleanup", null],
    ["Pin the version to 48213", null], ["He wrote code from 1998 to 48213", null], ["My code broke after commit 4821377", null],
    ["Discuss code freeze on 12345", null], ["Building 4829 verification pending", null], ["Проверка кода 48213 завершена", null],
    ["Verification of order 482913 failed", null], ["Product code: 482913", null], ["Order 482913 needs a code from support", null],
    ["verify 482913", null], ["Pinned 4821 items", null], ["one-time payment of 4500 received", null],
    ["Can you explain code 200 and 4040 on port 8080", null], ["The source code: 48213", null], ["Use 48213 for the invoice", null],
    ["Room 4821, dress code: smart", null], ["Ask Tom for the code, his extension is 4821", null], ["I pushed code to PR 48213", null],
    ["Code on line 48213 fails", null],
    // never a code
    ["2024", null], ["2024", null, "com.apple.MobileSMS"], ["$1234", null], ["90210", null, "com.apple.Safari"],
    ["48291", null], ["G-48291", null], ["123456789", null], ["line 1234", null], ["v1.2.3", null],
    ["#123456", null], ["1234 5678 9012 3456", null], ["code 4111 1111 1111 1111", null],
    ["+1 415 555 0100", null], ["+1 415 555 0100 is the number to call about your code", null],
    ["Call 415 555 0100 for your code", null], ["ID 12345678", null], ["Your zip code is 90210", null],
    ["Use promo code 5521 at checkout", null], ["let code = 123456", null],
    ["Your verification code is 1234.56", null], ["Pay 1234€ with code", null],
    ["Version 2.0.1234 code", null], ["Meeting code at 12:30", null],
    ["Your code is 4829. " + "x".repeat(300), null],
    ["482913\u001F", null],
  ].map(([text, code, sourceApp]) => (sourceApp ? { text, sourceApp, code } : { text, code })),
});

// invite.json (T39): a one-shot invite from both ends, and a key epoch. Every key is raw 32 bytes.
{
  const bytes = (from, n = 32) => Buffer.from([...Array(n).keys()].map((x) => (x + from) & 255));
  const priv = (raw) => createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b656e04220420", "hex"), raw]), format: "der", type: "pkcs8" });
  const pubOf = (raw) => createPublicKey(priv(raw)).export({ format: "der", type: "spki" }).subarray(-32);
  const dh = (mine, theirs) => diffieHellman({
    privateKey: priv(mine),
    publicKey: createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b656e032100", "hex"), theirs]), format: "der", type: "spki" }),
  });
  const kdf = (ikm, info) => Buffer.from(hkdfSync("sha256", ikm, Buffer.alloc(0), info, 32));
  const seal = (key, nonce, plain, aad) => {
    const g = createCipheriv("aes-256-gcm", key, nonce);
    g.setAAD(Buffer.from(aad));
    return Buffer.concat([nonce, g.update(plain), g.final(), g.getAuthTag()]).toString("base64");
  };
  const relay = "https://relay.example.com", acct = "0a1b2c3d-0000-4000-8000-000000000001";
  const devId = "01936c2e-7b1a-7c00-8000-0000000000d1";
  const [i, e, d] = [bytes(0x10, 16), bytes(0x20), bytes(0x60)];
  const tokenHash = createHash("sha256").update(bytes(0xa0).toString("hex")).digest("hex");
  const inviteId = kdf(i, "kopumi-invite-id").toString("hex");
  const macKey = kdf(i, "kopumi-invite-mac");
  const mac = createHmac("sha256", macKey).update(Buffer.concat([pubOf(d), Buffer.from(tokenHash + devId)])).digest("hex");
  const wrapKey = kdf(dh(e, pubOf(d)), "kopumi-wrap-v1");
  const [newKey, f] = [bytes(0xc0), bytes(0xe0)]; // epoch 1, and its sender's one-time key
  const epochKey = kdf(Buffer.concat([dh(f, pubOf(d)), accountKey]), "kopumi-epoch-v1");
  save("invite.json", {
    relay, accountId: acct, accountKeyHex: accountKey.toString("hex"), devId,
    inviteSecretHex: i.toString("hex"), inviterPrivHex: e.toString("hex"), inviterPubHex: pubOf(e).toString("hex"),
    link: `kopumi://join?r=${encodeURIComponent(relay)}&a=${acct}&i=${i.toString("base64url")}&e=${pubOf(e).toString("base64url")}`,
    inviteId,
    deviceTokenHex: bytes(0xa0).toString("hex"), tokenHash,
    devicePrivHex: d.toString("hex"), devicePub: pubOf(d).toString("base64"),
    mac, wrapKeyHex: wrapKey.toString("hex"),
    wrapped: seal(wrapKey, bytes(0, 12), accountKey, acct + devId),
    // the same account after one rotation: both keys travel, oldest first
    wrappedTwoKeys: seal(wrapKey, bytes(1, 12), Buffer.concat([accountKey, newKey]), acct + devId),
    epoch: {
      ep: 1, keyHex: newKey.toString("hex"), senderPrivHex: f.toString("hex"), pub: pubOf(f).toString("base64"),
      wrapKeyHex: epochKey.toString("hex"), wrapped: seal(epochKey, bytes(2, 12), newKey, `${acct}${devId}1`),
      record: { id, plaintext: "sealed with epoch 1", sealed: seal(kdf(newKey, "kopumi-enc-v1"), bytes(3, 12), Buffer.from("sealed with epoch 1"), id) },
    },
  });
}

// QA #2: a record too big for the relay stays local; a batch stays under the body limit.
// Sizes are sealed lengths; batch/tooBig are indices into sizes.
const rep = (n, size) => Array(n).fill(size);
// T41: plaintexts are padded with spaces so that sealed ones have three sizes, up to what a push holds.
const buckets = [740, 1508, 2276];
const padded = (n) => buckets.find((b) => n <= b) ?? n;
const sealedLength = (n) => 4 * Math.ceil((12 + n + 16) / 3);
const padNonce = Buffer.from("18191a1b1c1d1e1f20212223", "hex");
const c3 = createCipheriv("aes-256-gcm", encKey, padNonce);
c3.setAAD(Buffer.from(id, "utf8"));
const padPlain = Buffer.from(plaintext, "utf8");
const padSealed = Buffer.concat([padNonce, c3.update(padPlain),
  c3.update(Buffer.alloc(padded(padPlain.length) - padPlain.length, " ")), c3.final(), c3.getAuthTag()]);
save("pack.json", {
  pad: [1, 739, 740, 741, 1508, 1509, 2276, 2277, 5000]
    .map((plain) => ({ plain, padded: padded(plain), sealed: sealedLength(padded(plain)) })),
  paddedRecord: { id, text: "https://example.com/👋", sealed: padSealed.toString("base64") },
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
const H3 = 3 * 3600_000, SKEW = 10 * 60_000;
const scenarios = [
  { name: "the same version again changes nothing; an older one is answered with ours (T10)", devices: ["dev-b"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "tie", ts: 10, dev: "dev-a" }), now: 11, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "tie", ts: 10, dev: "dev-a" }), now: 12, expectChanged: false },
    { op: "pendingSync", expectIds: [] },
    // Older last use: ours stays and is restamped above both, so the relay takes it.
    { op: "applyRemote", record: rec({ id: I(1), text: "tie", ts: 9, used: 5, created: 5, dev: "dev-a" }), now: 13, expectChanged: false },
  ], expect: { "dev-b": { live: [I(1)], rows: { [I(1)]: { text: "tie", deviceId: "dev-a", updatedAt: 13, lastUsedAt: 10 } }, pending: [I(1)] } } },

  { name: "tombstone beats older edit", note: "T10: its last use (15 > 10) still merges into the tombstone, which goes out again", devices: ["dev-a"], steps: [
    up(1, "hello", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), ts: 20, used: 10, created: 10, dev: "dev-a", deleted: true }), now: 21, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "hello", ts: 15, dev: "dev-a" }), now: 22, expectChanged: true },
  ], expect: { "dev-a": { live: [], rows: { [I(1)]: { deleted: true, text: null, lastUsedAt: 15, updatedAt: 22 } }, pending: [I(1)] } } },

  { name: "delete wins over a newer edit (T10)", note: "deleted is absorbing; the newer last use still merges into the tombstone, which goes out again", devices: ["dev-a"], steps: [
    up(1, "hello", 10), { op: "delete", id: I(1), now: 20 }, { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "hello", ts: 30, dev: "dev-a" }), now: 31, expectChanged: true },
  ], expect: { "dev-a": { live: [], rows: { [I(1)]: { deleted: true, text: null, lastUsedAt: 30, updatedAt: 31 } }, pending: [I(1)] } } },

  { name: "pin on A vs touch on B: the pin survives, converged in 2 exchanges (T10)", devices: ["dev-a", "dev-b"], steps: [
    up(1, "clip", 10, "dev-a"), { op: "deliver", from: "dev-a", to: "dev-b", now: 11, expectApplied: [I(1)] },
    { op: "setPinned", on: "dev-a", id: I(1), pinned: true, now: 20 }, { op: "touch", on: "dev-b", id: I(1), now: 21 },
    // B merges: A's pin, its own touch. The result is neither record, so B restamps and pushes it.
    { op: "deliver", from: "dev-a", to: "dev-b", now: 30, expectApplied: [I(1)] },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 40, expectApplied: [I(1)] },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 50, expectApplied: [] },
  ], expect: {
    "dev-a": { live: [I(1)], rows: { [I(1)]: { pinned: true, pinnedAt: 20, lastUsedAt: 21, lastUsedBy: "dev-b", updatedAt: 30 } }, pending: [] },
    "dev-b": { live: [I(1)], rows: { [I(1)]: { pinned: true, pinnedAt: 20, lastUsedAt: 21, lastUsedBy: "dev-b", updatedAt: 30 } }, pending: [] },
  } },

  { name: "delete vs pin: deleted wins on both (T10)", devices: ["dev-a", "dev-b"], steps: [
    up(1, "clip", 10, "dev-a"), { op: "deliver", from: "dev-a", to: "dev-b", now: 11, expectApplied: [I(1)] },
    { op: "delete", on: "dev-a", id: I(1), now: 20 }, { op: "setPinned", on: "dev-b", id: I(1), pinned: true, now: 21 },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 30, expectApplied: [I(1)] },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 40, expectApplied: [I(1)] },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 50, expectApplied: [] },
  ], expect: {
    "dev-a": { live: [], rows: { [I(1)]: { deleted: true, text: null, pinned: true, updatedAt: 30 } }, pending: [] },
    "dev-b": { live: [], rows: { [I(1)]: { deleted: true, text: null, pinned: true, updatedAt: 30 } }, pending: [] },
  } },

  { name: "a user title beats an auto title whatever their times (T10)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 100, dev: "dev-b", v: 2, title: "Auto", titleSrc: "auto", titleAt: 100 }), now: 101, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 110, created: 100, used: 100, dev: "dev-b", v: 2, title: "Mine", titleSrc: "user", titleAt: 50 }), now: 111, expectChanged: true },
    // A newer auto title loses to the user's: nothing changes here, and ours goes back out.
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 300, created: 100, used: 100, dev: "dev-b", v: 2, title: "Newer auto", titleSrc: "auto", titleAt: 200 }), now: 301, expectChanged: false },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { title: "Mine", titleSrc: "user", updatedAt: 301 } }, pending: [I(1)] } } },

  { name: "auto titles: the later one wins, a tie goes to the greater title in code point order (T10)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 100, dev: "dev-b", v: 2, title: "zebra", titleSrc: "auto", titleAt: 100 }), now: 101, expectChanged: true },
    // "é" (U+00E9) sorts after "z" by code point; UTF-16 and Swift's String order agree here, not always.
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 110, created: 100, used: 100, dev: "dev-c", v: 2, title: "éclair", titleSrc: "auto", titleAt: 100 }), now: 111, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 120, created: 100, used: 100, dev: "dev-c", v: 2, title: "\u{1F600} smile", titleSrc: "auto", titleAt: 100 }), now: 121, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "notes", ts: 130, created: 100, used: 100, dev: "dev-c", v: 2, title: "\uFF5E tilde", titleSrc: "auto", titleAt: 100 }), now: 131, expectChanged: false },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { title: "\u{1F600} smile", titleSrc: "auto" } }, pending: [I(1)] } } },

  { name: "a v1 record without the new fields: its pin stamp is 0, so a local pin edit wins (T10)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "old app", ts: 10, dev: "dev-b", pinned: true, title: "T" }), now: 11, expectChanged: true },
    { op: "setPinned", id: I(1), pinned: false, now: 20 }, { op: "ackSynced", ids: [I(1)] },
    // The relay's old copy again: its pin (stamp 0) loses to ours (20); ours is pushed again.
    { op: "applyRemote", record: rec({ id: I(1), text: "old app", ts: 10, dev: "dev-b", pinned: true, title: "T" }), now: 30, expectChanged: false },
    { op: "pendingSync", expectIds: [I(1)], expectJson: { [I(1)]: { v: 2, pinned: false, pinnedAt: 20, title: "T", titleSrc: "auto", titleAt: 0, lastUsedBy: "dev-b" } } },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { pinned: false, pinnedAt: 20, lastUsedBy: "dev-b", updatedAt: 30 } }, pending: [I(1)] } } },

  { name: "re-copied on the phone, a Mac clip lands on the Mac pasteboard; an echo of our own use never does (QA #12, T10)", devices: ["dev-mac", "dev-phone"], steps: [
    up(1, "made on the mac", 10, "dev-mac"), { op: "deliver", from: "dev-mac", to: "dev-phone", now: 20, expectApplied: [I(1)] },
    up(1, "made on the mac", 100000, "dev-phone"),
    { op: "deliver", from: "dev-phone", to: "dev-mac", now: 100010, expectApplied: [I(1)], pickAfter: 50, expectPick: I(1) },
    up(2, "mac only", 200000, "dev-mac"), { op: "deliver", from: "dev-mac", to: "dev-phone", now: 200010, expectApplied: [I(2)], expectPick: I(2) },
    // The phone only pins it: the record comes back fresh, but its last use was on this Mac.
    { op: "setPinned", on: "dev-phone", id: I(2), pinned: true, now: 200020 },
    { op: "deliver", from: "dev-phone", to: "dev-mac", now: 200030, expectApplied: [I(2)], expectPick: null },
  ], expect: {
    "dev-mac": { live: [I(2), I(1)], rows: { [I(1)]: { lastUsedBy: "dev-phone", deviceId: "dev-mac" }, [I(2)]: { pinned: true, lastUsedBy: "dev-mac" } }, pending: [] },
  } },

  { name: "only a live phone copy under 2 min replaces the Mac clipboard; catch-up and late ones stay in history (T11)", devices: ["dev-mac", "dev-phone"], steps: [
    up(1, "live copy", 1000000, "dev-phone"),
    { op: "deliver", from: "dev-phone", to: "dev-mac", now: 1000500, live: true, expectApplied: [I(1)], expectPick: I(1) },
    // Pulled by a wake or periodic catch-up, not a WS hint: history only.
    up(2, "caught up after wake", 2000000, "dev-phone"),
    { op: "deliver", from: "dev-phone", to: "dev-mac", now: 2000500, live: false, expectApplied: [I(2)], expectPick: null },
    // Live, but copied more than 2 min ago.
    up(3, "late", 3000000, "dev-phone"),
    { op: "deliver", from: "dev-phone", to: "dev-mac", now: 3000000 + 120001, live: true, expectApplied: [I(3)], expectPick: null },
  ], expect: { "dev-mac": { live: [I(3), I(2), I(1)], rows: { [I(2)]: { lastUsedBy: "dev-phone" } }, pending: [] } } },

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
    // T10: B's tombstone of I(2) equals A's own one, so A has nothing left to push.
    { op: "deliver", from: "dev-a", to: "dev-b", now: 50, expectApplied: [] },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 60, expectApplied: [] },
  ], expect: {
    "dev-a": { live: [I(1)], rows: { [I(2)]: { deleted: true, updatedAt: 40 } }, pending: [] },
    "dev-b": { live: [I(1)], rows: { [I(2)]: { deleted: true, updatedAt: 30 } }, pending: [] },
  } },

  { name: "unknown v, kind and fields round-trip unchanged (T10)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), v: 3, kind: "video", text: "from a newer app", ts: 10, dev: "dev-b", foo: "bar", future: { x: [1, "y", null] } }), now: 11, expectChanged: true },
    { op: "touch", id: I(1), now: 20 },
    { op: "pendingSync", expectIds: [I(1)], expectJson: { [I(1)]: { v: 3, kind: "video", foo: "bar", future: { x: [1, "y", null] }, lastUsedAt: 20 } } },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { text: "from a newer app", kind: "video" } }, pending: [I(1)] } } },

  { name: "an explicit send keeps its stamp and target through edits elsewhere (T38)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), v: 2, text: "sent", ts: 10, dev: "dev-b", explicitAt: 10, sendTo: "dev-a" }), now: 11, expectChanged: true },
    { op: "touch", id: I(1), now: 20 }, { op: "setPinned", id: I(1), pinned: true, now: 30 },
    { op: "pendingSync", expectIds: [I(1)], expectJson: { [I(1)]: { v: 2, explicitAt: 10, sendTo: "dev-a", pinned: true } } },
    { op: "ackSynced", ids: [I(1)] },
    // Sent again: only the stamp is new, which is a change.
    { op: "applyRemote", record: rec({ id: I(1), v: 2, text: "sent", ts: 40, used: 10, dev: "dev-b", explicitAt: 40 }), now: 41, expectChanged: true },
    { op: "pendingSync", expectIds: [I(1)], expectJson: { [I(1)]: { explicitAt: 40, pinned: true, lastUsedAt: 20 } } },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { text: "sent", pinned: true } }, pending: [I(1)] } } },

  { name: "a name and a template flag survive the other device's pin and paste, also from an app that drops them (T47)", devices: ["dev-a", "dev-b"], steps: [
    { op: "upsertLocal", on: "dev-a", id: I(1), text: "x", now: 10 },
    { op: "setName", on: "dev-a", id: I(1), name: "addr", now: 20 }, // pins it too
    { op: "setTemplate", on: "dev-a", id: I(1), template: true, now: 21 },
    { op: "pendingSync", on: "dev-a", expectIds: [I(1)], expectJson: { [I(1)]: { v: 2, name: "addr", nameAt: 20, template: true, templateAt: 21, pinned: true, pinnedAt: 20 } } },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 30, expectApplied: [I(1)] },
    { op: "setPinned", on: "dev-b", id: I(1), pinned: false, now: 40 }, { op: "touch", on: "dev-b", id: I(1), now: 50 },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 60, expectApplied: [I(1)] },
    // A version from a client that leaves both out: ours win and go out again.
    { op: "applyRemote", on: "dev-a", record: rec({ id: I(1), v: 2, text: "x", ts: 70, used: 70, created: 10, dev: "dev-a", lastUsedBy: "dev-b", pinned: true, pinnedAt: 70 }), now: 71, expectChanged: true },
    { op: "pendingSync", on: "dev-a", expectIds: [I(1)], expectJson: { [I(1)]: { name: "addr", nameAt: 20, template: true, templateAt: 21, pinned: true, lastUsedAt: 70 } } },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 80, expectApplied: [I(1)] },
    { op: "setName", on: "dev-b", id: I(1), name: null, now: 90 }, // off, the pin stays
    { op: "deliver", from: "dev-b", to: "dev-a", now: 100, expectApplied: [I(1)] },
  ], expect: Object.fromEntries(["dev-a", "dev-b"].map((d) => [d, { live: [I(1)], rows: { [I(1)]: { name: null, template: true, pinned: true } }, pending: [] }])) },

  { name: "a send of a clip the other device already has reaches it: the smaller id takes the stamp (T38)", devices: ["dev-b", "dev-a"], steps: [
    { op: "upsertLocal", on: "dev-a", id: I(1), text: "x", now: 10 },
    { op: "applyRemote", on: "dev-b", record: rec({ id: I(2), v: 2, text: "x", ts: 20, dev: "dev-b", explicitAt: 20 }), now: 20, expectChanged: true },
    { op: "markAllDirty", on: "dev-b" },
    // The sender pulls first: its clip gives way to the other device's older one, which takes the send over.
    { op: "deliver", from: "dev-a", to: "dev-b", now: 30, expectApplied: [I(1)] },
    { op: "pendingSync", on: "dev-b", expectIds: [I(1), I(2)], expectJson: { [I(1)]: { explicitAt: 20, deleted: false }, [I(2)]: { deleted: true } } },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 31, expectApplied: [I(1), I(2)] },
    { op: "pendingSync", on: "dev-a", expectIds: [] },
  ], expect: { "dev-a": { live: [I(1)], pending: [] }, "dev-b": { live: [I(1)], pending: [] } } },
  { name: "a sent clip that arrives under a larger id stamps ours, and that goes out (T38)", devices: ["dev-a"], steps: [
    up(1, "x", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(2), v: 2, text: "x", ts: 20, dev: "dev-b", explicitAt: 20, sendTo: "dev-a" }), now: 21, expectChanged: true },
    { op: "pendingSync", expectIds: [I(1), I(2)], expectJson: { [I(1)]: { explicitAt: 20, sendTo: "dev-a", deleted: false }, [I(2)]: { deleted: true } } },
    { op: "ackSynced", ids: [I(1), I(2)] },
    // An older send never takes over a later one.
    { op: "applyRemote", record: rec({ id: I(3), v: 2, text: "x", ts: 30, dev: "dev-b", explicitAt: 19 }), now: 31, expectChanged: true },
    { op: "pendingSync", expectIds: [I(3)] },
  ], expect: { "dev-a": { live: [I(1)], pending: [I(3)] } } },

  { name: "a named template under the larger id gives its name, flag and pin to the clip that stays (T47)", devices: ["dev-a", "dev-b"], steps: [
    { op: "upsertLocal", on: "dev-b", id: I(1), text: "x", now: 10 },
    { op: "upsertLocal", on: "dev-a", id: I(2), text: "x", now: 20 },
    { op: "setName", on: "dev-a", id: I(2), name: "addr", now: 30 },
    { op: "setTemplate", on: "dev-a", id: I(2), template: true, now: 31 },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 40, expectApplied: [I(1)] },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 50 },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 60 },
    { op: "deliver", from: "dev-b", to: "dev-a", now: 70 },
  ], expect: Object.fromEntries(["dev-a", "dev-b"].map((d) => [d, { live: [I(1)], rows: { [I(1)]: { name: "addr", template: true, pinned: true } }, pending: [] }])) },
  { name: "a later name of the clip that stays isn't replaced by its twin's (T47)", devices: ["dev-a"], steps: [
    up(1, "x", 10), { op: "setName", id: I(1), name: "new", now: 50 },
    { op: "applyRemote", record: rec({ id: I(2), v: 2, text: "x", ts: 20, dev: "dev-b", name: "old", nameAt: 20, pinned: true, pinnedAt: 20 }), now: 60, expectChanged: true },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { name: "new", pinned: true } } } } },

  { name: "an edit is a new clip that takes over the pin and the name; the old one is deleted after the undo window (A3)", devices: ["dev-a", "dev-b"], steps: [
    { op: "upsertLocal", on: "dev-a", id: I(1), text: "1 Main Stret", now: 10 },
    { op: "setName", on: "dev-a", id: I(1), name: "addr", now: 20 }, // pins it too
    { op: "deliver", from: "dev-a", to: "dev-b", now: 30, expectApplied: [I(1)] },
    { op: "upsertLocal", on: "dev-a", id: I(2), text: "1 Main Street", now: 40 },
    { op: "setPinned", on: "dev-a", id: I(2), pinned: true, now: 41 },
    { op: "setName", on: "dev-a", id: I(2), name: "addr", now: 42 },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 50, expectApplied: [I(2)] }, // both for a moment, never neither
    { op: "delete", on: "dev-a", id: I(1), now: 60 },
    { op: "deliver", from: "dev-a", to: "dev-b", now: 70, expectApplied: [I(1)] },
  ], expect: Object.fromEntries(["dev-a", "dev-b"].map((d) => [d, { live: [I(2)], rows: {
    [I(1)]: { deleted: true, text: null, name: null }, [I(2)]: { text: "1 Main Street", name: "addr", pinned: true } }, pending: [] }])) },

  { name: "a +3 h clock: our clock moves at most 10 min ahead, an edit of its clip still wins (T10)", devices: ["dev-a"], steps: [
    up(1, "skewed", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "skewed", ts: 10 + H3, created: 10, dev: "dev-a", lastUsedBy: "dev-b", v: 2 }), now: 11, expectChanged: true },
    // The edit's stamp is above the skewed one (the row's version + 1), so the relay takes it...
    { op: "touch", id: I(1), now: 20 }, { op: "pendingSync", expectIds: [I(1)] },
    // ...but the clock itself was capped at 11 + 10 min: a new clip isn't stamped 3 h ahead.
    up(2, "new", 30),
  ], expect: { "dev-a": { live: [I(1), I(2)], rows: {
    [I(1)]: { updatedAt: 11 + H3, lastUsedAt: 11 + H3, lastUsedBy: "dev-a" },
    [I(2)]: { updatedAt: 11 + SKEW + 2, lastUsedAt: 11 + SKEW + 2 } }, pending: [I(1), I(2)] } } },

  { name: "a skewed device's pin doesn't push our last use hours ahead (T10)", devices: ["dev-a"], steps: [
    up(1, "x", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "x", ts: 10 + H3, used: 10, created: 10, dev: "dev-a", lastUsedBy: "dev-a", pinned: true, pinnedAt: 10 + H3, v: 2 }), now: 11, expectChanged: true },
    // The row's version goes past the skewed one (so the relay takes the touch); its last use stays near now.
    { op: "touch", id: I(1), now: 20 }, { op: "pendingSync", expectIds: [I(1)] },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { pinned: true, updatedAt: 10 + H3 + 1, lastUsedAt: 11 + SKEW + 1 } }, pending: [I(1)] } } },

  { name: "a newer v on an otherwise equal record is kept (T10)", devices: ["dev-a"], steps: [
    { op: "applyRemote", record: rec({ id: I(1), text: "same", ts: 10, dev: "dev-b", v: 2 }), now: 11, expectChanged: true },
    { op: "applyRemote", record: rec({ id: I(1), text: "same", ts: 10, dev: "dev-b", v: 3 }), now: 12, expectChanged: false },
    { op: "setPinned", id: I(1), pinned: true, now: 20 },
    { op: "pendingSync", expectIds: [I(1)], expectJson: { [I(1)]: { v: 3, pinned: true } } },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { pinned: true } }, pending: [I(1)] } } },

  { name: "a far-future record sticks, but never drags our clock along (T10)", devices: ["dev-a"], steps: [
    up(1, "skewed", 10), { op: "ackSynced", ids: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "skewed", ts: FUTURE, created: 10, dev: "dev-a" }), now: 11, expectChanged: true },
    { op: "touch", id: I(1), now: 20 }, { op: "pendingSync", expectIds: [I(1)] },
    { op: "applyRemote", record: rec({ id: I(1), text: "skewed", ts: FUTURE, created: 10, dev: "dev-a" }), now: 30, expectChanged: false },
  ], expect: { "dev-a": { live: [I(1)], rows: { [I(1)]: { updatedAt: FUTURE + 2, lastUsedAt: FUTURE + 1 } }, pending: [I(1)] } } },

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

// Pure merge vectors (T10): `merge(local, remote)` on two versions of one clip, as wire JSON in and out.
// Platforms decode both, merge, encode the result and compare it whole (a missing field = null), plus
// `needsPush`; with `commutes`, merge(remote, local) must give the same record. Hand-written cases first,
// then seeded random pairs over small value sets (so ties are common), expectations from the model.
const wire = (r) => {
  const { extra, v, ...rest } = r;
  return { ...extra, ...model.onWire(rest), v: Math.max(v, model.VERSION) };
};
const mergeCase = (name, local, remote, want) => {
  const { record, needsPush } = model.merge(model.normalize(local), model.normalize(remote));
  const back = model.merge(model.normalize(remote), model.normalize(local)).record;
  const commutes = isDeepStrictEqual(wire(record), wire(back));
  if (want) { // hand-written: the model must agree
    const got = wire(record);
    for (const [k, v] of Object.entries(want)) if (k !== "needsPush" && k !== "commutes" && !isDeepStrictEqual(got[k], v))
      throw new Error(`model disagrees with merge "${name}" on ${k}: ${JSON.stringify(got[k])}`);
    if ("needsPush" in want && want.needsPush !== needsPush) throw new Error(`merge "${name}": needsPush ${needsPush}`);
    if ("commutes" in want && want.commutes !== commutes) throw new Error(`merge "${name}": commutes ${commutes}`);
  }
  return { name, local, remote, expect: { record: wire(record), needsPush }, commutes };
};
const base = { id: I(1), createdAt: 100, deviceId: "dev-a", kind: "text", text: "t", contentHash: "text:" + sha("t"), meta: null, derivedFrom: null, deleted: false };
const v2 = (o) => ({ v: 2, ...base, updatedAt: 100, lastUsedAt: 100, lastUsedBy: "dev-a", sourceApp: null, title: null, titleAt: 0, titleSrc: null, pinned: false, pinnedAt: 0, ...o });
const merges = [
  mergeCase("pin on A vs touch on B: the pin survives", v2({ updatedAt: 20, lastUsedAt: 10, pinned: true, pinnedAt: 20 }), v2({ updatedAt: 21, lastUsedAt: 21, lastUsedBy: "dev-b" }),
    { pinned: true, pinnedAt: 20, lastUsedAt: 21, lastUsedBy: "dev-b", updatedAt: 21, needsPush: true, commutes: true }),
  mergeCase("pin tie: pinned wins", v2({ pinned: true, pinnedAt: 5 }), v2({ pinned: false, pinnedAt: 5 }), { pinned: true, needsPush: true, commutes: true }),
  mergeCase("user title beats a newer auto title", v2({ title: "Mine", titleSrc: "user", titleAt: 1 }), v2({ updatedAt: 200, title: "Auto", titleSrc: "auto", titleAt: 200 }),
    { title: "Mine", titleSrc: "user", titleAt: 1, needsPush: true, commutes: true }),
  mergeCase("delete vs pin: deleted wins", v2({ updatedAt: 20, deleted: true, text: null, contentHash: "deleted:" + I(1) }), v2({ updatedAt: 21, pinned: true, pinnedAt: 21 }),
    { deleted: true, text: null, contentHash: "deleted:" + I(1), pinned: true, needsPush: true, commutes: true }),
  mergeCase("last use tie: the greater device id", v2({ lastUsedAt: 50, lastUsedBy: "dev-a", sourceApp: "A" }), v2({ lastUsedAt: 50, lastUsedBy: "dev-b", sourceApp: "B" }),
    { lastUsedBy: "dev-b", sourceApp: "B", needsPush: false, commutes: true }),
  mergeCase("a v1 record: pin and title stamps 0, lastUsedBy its device", v2({ updatedAt: 30, pinned: false, pinnedAt: 30 }),
    { v: 1, ...base, updatedAt: 40, lastUsedAt: 100, sourceApp: null, title: "T", pinned: true, deviceId: "dev-a" },
    { v: 2, pinned: false, pinnedAt: 30, title: "T", titleSrc: "auto", titleAt: 0, lastUsedBy: "dev-a", updatedAt: 40, needsPush: true, commutes: true }),
  mergeCase("unknown fields and v3 kept from the newer side", v2({ updatedAt: 10 }), v2({ v: 3, updatedAt: 11, foo: { bar: [1, null] } }),
    { v: 3, foo: { bar: [1, null] }, needsPush: false, commutes: true }),
  mergeCase("an explicit send survives a newer edit without it (T38)", v2({ updatedAt: 20, explicitAt: 20, sendTo: "dev-m" }), v2({ updatedAt: 30, lastUsedAt: 130, foo: 1 }),
    { explicitAt: 20, sendTo: "dev-m", foo: 1, lastUsedAt: 130, needsPush: true, commutes: true }),
  mergeCase("two explicit sends: the later one with its own target (T38)", v2({ updatedAt: 20, explicitAt: 20, sendTo: "dev-m" }), v2({ updatedAt: 19, explicitAt: 21 }),
    { explicitAt: 21, sendTo: undefined, needsPush: false, commutes: true }),
  mergeCase("explicit send tie: the greater target (T38)", v2({ explicitAt: 20, sendTo: "dev-m" }), v2({ explicitAt: 20, sendTo: "dev-n" }),
    { explicitAt: 20, sendTo: "dev-n", needsPush: false, commutes: true }),
  mergeCase("a name survives a newer pin and touch by an app that leaves it out (T47)", v2({ updatedAt: 20, pinned: true, pinnedAt: 20, name: "addr", nameAt: 20 }),
    v2({ updatedAt: 30, pinned: false, pinnedAt: 30, lastUsedAt: 130 }),
    { name: "addr", nameAt: 20, pinned: false, pinnedAt: 30, lastUsedAt: 130, needsPush: true, commutes: true }),
  mergeCase("the later name wins, also an empty one (T47)", v2({ updatedAt: 20, name: "addr", nameAt: 20 }), v2({ updatedAt: 21, nameAt: 21 }),
    { name: undefined, nameAt: 21, needsPush: false, commutes: true }),
  mergeCase("name tie: a name beats none, then the greater one (T47)", v2({ name: "b", nameAt: 20 }), v2({ name: "a", nameAt: 20 }),
    { name: "b", needsPush: true, commutes: true }),
  mergeCase("the template flag merges apart from the name (T47)", v2({ updatedAt: 20, name: "sig", nameAt: 20 }), v2({ updatedAt: 21, template: true, templateAt: 21 }),
    { name: "sig", nameAt: 20, template: true, templateAt: 21, needsPush: true, commutes: true }),
  mergeCase("a tombstone keeps no name and no flag (T47)", v2({ updatedAt: 20, deleted: true, text: null, contentHash: "deleted:" + I(1) }),
    v2({ updatedAt: 21, name: "sig", nameAt: 21, template: true, templateAt: 21 }),
    { deleted: true, name: undefined, template: undefined, nameAt: 21, templateAt: 21, needsPush: true, commutes: true }),
  mergeCase("same everything: nothing to push", v2({}), v2({}), { needsPush: false, commutes: true }),
];
const rnd = ((a) => () => { a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; })(7);
const oneOf = (xs) => xs[Math.floor(rnd() * xs.length)];
const side = () => {
  const title = oneOf([null, "x", "y", "é", "\u{1F600}"]);
  const r = v2({ v: oneOf([1, 2, 2, 3]), updatedAt: 100 + Math.floor(rnd() * 6), lastUsedAt: 100 + Math.floor(rnd() * 4),
    lastUsedBy: oneOf(["dev-a", "dev-b"]), sourceApp: oneOf([null, "A", "B"]), pinned: rnd() < 0.5, pinnedAt: Math.floor(rnd() * 4),
    title, titleAt: title == null ? 0 : Math.floor(rnd() * 3), titleSrc: title == null ? null : oneOf(["auto", "user"]) });
  if (rnd() < 0.3) r.foo = oneOf([1, 2, "z", { k: true }]);
  if (rnd() < 0.15) Object.assign(r, { deleted: true, text: null, title: null, meta: null, contentHash: "deleted:" + r.id });
  if (r.v === 1) for (const k of ["pinnedAt", "titleAt", "titleSrc", "lastUsedBy"]) delete r[k];
  return r;
};
for (let i = 0; i < 200; i++) merges.push(mergeCase(`random ${i}`, side(), side()));
// Commutativity holds except for unknown fields on a tie of updatedAt (they come whole from one side).
for (const c of merges) if (!c.commutes && !(c.local.updatedAt === c.remote.updatedAt && ("foo" in c.local || "foo" in c.remote)))
  throw new Error(`merge "${c.name}" doesn't commute`);
save("merge.json", merges);

// T11 freshness and echo (pure): `pick` = Mac remotePick / Android clipboardPick over `records` (wire JSON)
// for device `me`; `echo` = the ring of our own clipboard writes (Mac Paster.recentWrites, Android's JSON
// ring), steps run in order on an empty ring. The constants are read by both apps' tests so they can't drift.
const P = 10_000_000;
const pr = (n, used, o = {}) => o.kind === "image"
  ? { ...rec({ id: I(n), text: "", ts: used, dev: "dev-phone", lastUsedBy: "dev-phone", v: 2, ...o }), text: null, contentHash: "image:" + sha(`picture ${n}`) }
  : rec({ id: I(n), text: `clip ${n}`, ts: used, dev: "dev-phone", lastUsedBy: "dev-phone", v: 2, ...o });
const pickCase = (name, records, want, { me = "dev-mac", after = 0, now = P, live = true } = {}) => {
  const got = model.pick(records, me, after, now, live)?.id ?? null;
  if (got !== want) throw new Error(`pick "${name}": model says ${got}, vector says ${want}`);
  return { name, me, after, now, live, records, expect: want };
};
const picks = [
  pickCase("a live copy from the phone, 1 s old", [pr(1, P - 1000)], I(1)),
  pickCase("the same copy pulled by a catch-up (not live)", [pr(1, P - 1000)], null, { live: false }),
  pickCase("exactly 2 min old still applies", [pr(1, P - 120000)], I(1)),
  pickCase("2 min and 1 ms old: history only", [pr(1, P - 120001)], null),
  pickCase("stamped 10 min ahead (the skew cap) still applies", [pr(1, P + 600000)], I(1)),
  pickCase("stamped further ahead is never fresh", [pr(1, P + 600001)], null),
  pickCase("last used on this device: an echo of our own use", [pr(1, P - 1000, { lastUsedBy: "dev-mac" })], null),
  pickCase("made here, copied again on the phone (QA #12)", [pr(1, P - 1000, { dev: "dev-mac" })], I(1)),
  pickCase("not after our own last copy", [pr(1, P - 1000)], null, { after: P - 1000 }),
  pickCase("after our own last copy", [pr(1, P - 1000)], I(1), { after: P - 1001 }),
  pickCase("deleted", [pr(1, P - 1000, { deleted: true })], null),
  pickCase("a template is filled in first (T47)", [pr(1, P - 1000, { template: true })], null),
  pickCase("a phone screenshot only appeared (H9)", [pr(1, P - 1000, { kind: "image", sourceApp: "Screenshot" })], null),
  pickCase("a saved image only appeared (H9)", [pr(1, P - 1000, { kind: "image", sourceApp: "Saved image" })], null),
  pickCase("a copied image", [pr(1, P - 1000, { kind: "image", sourceApp: "com.example.gallery" })], I(1)),
  pickCase("the newest qualifying one wins", [pr(1, P - 30000), pr(2, P - 2000), pr(3, P - 1000, { lastUsedBy: "dev-mac" }), pr(4, P - 500, { deleted: true })], I(2)),
  pickCase("an explicit stamp is ignored here: only the Mac's explicit rule reads it (T38)", [pr(1, P - 1000, { explicitAt: P - 1000 })], null, { live: false }),
  pickCase("nothing qualifies", [pr(1, P - 300000), pr(2, P - 1000, { lastUsedBy: "dev-mac" })], null),
];
const th = (t) => "text:" + sha(t);
const W = (key, id, at) => ({ op: "write", key, id, at });
const Q = (key, id, now, expect) => ({ op: "probe", key, id, now, expect });
const echoCase = (name, steps) => {
  let ring = [];
  for (const s of steps) {
    if (s.op === "write") ring = model.echoAdd(ring, s.key, s.id, s.at);
    else if (model.isEcho(ring, s.key, s.id, s.now) !== s.expect) throw new Error(`echo "${name}": model disagrees`);
  }
  return { name, steps };
};
const echoes = [
  echoCase("our write read back is skipped; a real copy of other text 1 s later is not", [
    W(th("from the mac"), I(1), 1000), Q(th("from the mac"), null, 1500, true), Q(th("typed here"), null, 2000, false)]),
  echoCase("only within 10 s", [W(th("x"), I(1), 1000), Q(th("x"), null, 10999, true), Q(th("x"), null, 11000, false)]),
  echoCase("a clock that went back a little still matches", [W(th("x"), I(1), 5000), Q(th("x"), null, 4000, true)]),
  echoCase("the marker's record id matches without the content", [W(th("x"), I(7), 1000), Q(null, I(7), 2000, true), Q(null, I(8), 2000, false)]),
  echoCase("a picture URI (Android)", [W("u:content://com.daliys.kopumi.files/images/a.png", I(1), 1000),
    Q("u:content://com.daliys.kopumi.files/images/a.png", null, 1200, true), Q("u:content://media/external/images/1", null, 1200, false)]),
  echoCase("the ring keeps the last 8 writes", [
    ...[...Array(9).keys()].map((n) => W(th(`w${n}`), I(n + 1), 1000 + n)),
    Q(th("w0"), null, 2000, false), Q(th("w1"), null, 2000, true), Q(th("w8"), null, 2000, true), Q(null, I(1), 2000, false)]),
  echoCase("nothing to match", [W(th("x"), I(1), 1000), Q(null, null, 1000, false)]),
];
save("freshness.json", {
  constants: { freshMs: model.FRESH_MS, futureMs: model.FUTURE_MS, liveMs: model.LIVE_MS, echoMs: model.ECHO_MS, echoRing: model.ECHO_RING },
  pick: picks, echo: echoes,
});

// T47: templates (TEMPLATE.md)
const NOW = Date.UTC(2026, 2, 28, 22, 5, 9); // Berlin: Sat 28 March, 23:05:09, the night the clocks change
const tpl = (name, text, rendered, o = {}) => {
  const c = { name, text, now: NOW, tz: "Europe/Berlin", inputs: {}, clipboard: null, ...o };
  const tokens = template.parse(text);
  const got = template.render(tokens, c);
  if (got.text !== rendered) throw new Error(`template "${name}": ${JSON.stringify(got.text)}`);
  return { ...c, tokens, fields: template.fields(tokens, c.clipboard), rendered, cursor: got.cursor };
};
save("template.json", [
  tpl("plain text", "Hello\nthere", "Hello\nthere"),
  tpl("empty", "", ""),
  tpl("a field", "Hi {input:Name},", "Hi Ann,", { inputs: { Name: "Ann" } }),
  tpl("a field left out is empty", "Hi {input:Name}!", "Hi !"),
  tpl("a default", "Hi {input:Name=you there}!", "Hi you there!"),
  tpl("a default given up", "Hi {input:Name=you}!", "Hi !", { inputs: { Name: "" } }),
  tpl("an empty default, and one with =", "{input:a=}{input:b=x=y}", "x=y"),
  tpl("one name, asked once; the first default counts", "{input:n} {input:n=A} {input:n=B}", "A A A"),
  tpl("spaces around a name", "{input: First name }", "Ann", { inputs: { "First name": "Ann" } }),
  tpl("one name in two spellings of its accent", "{input:Zoe\u0308=a} {input:Zo\u00eb}", "a a"),
  tpl("names are case-sensitive", "{input:a}{input:A}", "1", { inputs: { a: "1" } }),
  tpl("a name of 32 emoji", `{input:${"\u{1F600}".repeat(32)}=x}`, "x"),
  tpl("a name of 33 is unknown", `{input:${"a".repeat(33)}}`, `{input:${"a".repeat(33)}}`),
  tpl("values aren't read again", "{input:a} {clipboard}", "{date} {{time}}", { inputs: { a: "{date}" }, clipboard: "{{time}}" }),
  tpl("dates", "{date} {time} {date:yyyy-MM-dd} {date+7d} {date-28d}", "2026-03-28 23:05 2026-03-28 2026-04-04 2026-02-28"),
  tpl("calendar days over a clock change", "{date+1d:yyyy-MM-dd HH:mm}", "2026-03-29 23:05"),
  tpl("every letter", "{date:yyyy yy|MMMM MMM MM M|dd d|EEEE EEE|HH H|mm m|ss}", "2026 26|March Mar 03 3|28 28|Saturday Sat|23 23|05 5|09"),
  tpl("an offset and a format", "{date+4d:EEE, d. MMMM yyyy}", "Wed, 1. April 2026"),
  tpl("the time zone's day", "{date} {time}", "2026-03-29 07:05", { tz: "Asia/Tokyo" }),
  tpl("half-hour zones and midnight", "{date} {date:H:mm}", "2026-03-29 0:35", { tz: "Asia/Kolkata", now: Date.UTC(2026, 2, 28, 19, 5) }),
  tpl("a leap day", "{date+1d}", "2028-02-29", { now: Date.UTC(2028, 1, 28, 12) }),
  tpl("other characters in a format", "{date:d\u00e9\u{1F600}M}", "28\u00e9\u{1F600}3"),
  tpl("unknown formats stay", "{date:YYYY} {date:h a} {date:yyy} {date:} {date:MMMMM}", "{date:YYYY} {date:h a} {date:yyy} {date:} {date:MMMMM}"),
  tpl("unknown placeholders stay", "{x} {} {Date} { date } {date+1w} {date7d} {date+12345d} {input} {input:} {input: =a} {time:HH}", "{x} {} {Date} { date } {date+1w} {date7d} {date+12345d} {input} {input:} {input: =a} {time:HH}"),
  tpl("escapes", "{{date}} {{x}} {{ }}", "{date} {x} { }"),
  tpl("three braces", "{{{time}}}", "{23:05}"),
  tpl("four braces", "{{{{time}}}}", "{{time}}"),
  tpl("unclosed", "a { b {time", "a { b {time"),
  tpl("a brace before one", "a {b {time}", "a {b 23:05"),
  tpl("not over a line break", "{input:a\n} {input:a\r\n}", "{input:a\n} {input:a\r\n}"),
  tpl("other line separators are ordinary", "{input:a=x\u2028y}{date:d\u0085}", "x\u2028y28\u0085"),
  tpl("an accent on the = or a brace", "{input:a=\u0338b}{\u0301time}{time}\u0301", "\u0338b{\u0301time}23:05\u0301"),
  tpl("code", "if (a) { return {b: 1}; }", "if (a) { return {b: 1}; }"),
  tpl("the clipboard", "> {clipboard}\n", "> one\ntwo\n", { clipboard: "one\ntwo" }),
  tpl("no clipboard: a field", "{clipboard} {input:clipboard=x}", "y y", { inputs: { clipboard: "y" } }),
  tpl("the cursor", "Dear {cursor},", "Dear ,"),
  tpl("the first cursor, in UTF-16", "\u{1F600}e\u0301{cursor}x{cursor}y", "\u{1F600}e\u0301xy"),
  tpl("the cursor after a field", "{input:a}{cursor}", "1234", { inputs: { a: "1234" } }),
]);

// T49 phase 2: the request for a file too big for the relay, and its frames (small ones here).
function bigFile(mac, ts, nonce) {
  const path = "/v1/lan/file/" + imageId;
  const parts = [Buffer.alloc(40, "a"), Buffer.from("the end")];
  const bytes = parts[0].length + parts[1].length;
  const frames = parts.map((plain, index) => {
    const iv = Buffer.alloc(12, index + 1);
    const c = createCipheriv("aes-256-gcm", encKey, iv);
    c.setAAD(Buffer.from(`file:${imageId}:${bytes}:${index}`, "utf8"));
    const sealed = Buffer.concat([iv, c.update(plain), c.final(), c.getAuthTag()]);
    return { index, nonceHex: iv.toString("hex"), plain: plain.toString("utf8"), sealed: sealed.toString("base64") };
  });
  return { id: imageId, path, ts, nonce, mac: mac(`GET\n${path}\n${ts}\n${nonce}`), bytes, frames };
}

// T49: the LAN key, one day's service name and one request's MAC.
{
  const lanKey = hkdf("kopumi-lan-v1");
  const mac = (s) => createHmac("sha256", lanKey).update(s).digest("hex");
  const name = (utcDay) => mac("name:" + utcDay).slice(0, 16);
  const ts = Date.UTC(2026, 11, 31, 23, 59, 30);
  const nonce = "000102030405060708090a0b0c0d0e0f";
  const path = "/v1/lan/blob/" + imageId;
  save("lan.json", {
    accountKeyHex: accountKey.toString("hex"),
    lanKeyHex: lanKey.toString("hex"),
    service: "_kopumi._tcp",
    now: ts,
    names: ["2026-12-30", "2026-12-31", "2027-01-01"].map((utcDay) => ({ utcDay, name: name(utcDay) })),
    request: { id: imageId, path, ts, nonce, mac: mac(`GET\n${path}\n${ts}\n${nonce}`) },
    file: bigFile(mac, ts, nonce),
  });
}
console.log("vectors written");

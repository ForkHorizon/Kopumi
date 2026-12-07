// protocol/ is canonical in the Mac repo (KopumiMacOs) and copied byte for byte into KopumiAndroind
// and KopumiWeb by scripts/sync-protocol.sh. PROTOCOL.sha256 is sha256 over the sorted file list
// and contents. `node protocol/check-hash.mjs` fails if this copy differs; `--write` updates it.
// Node, no deps, so it runs in every repo's CI.
import { createHash } from "node:crypto";
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL(".", import.meta.url));
const files = readdirSync(root, { recursive: true, withFileTypes: true })
  .filter((e) => e.isFile() && e.name !== "PROTOCOL.sha256")
  .map((e) => relative(root, join(e.parentPath, e.name)).split(sep).join("/"))
  .filter((f) => !f.split("/").some((part) => part.startsWith("."))) // like sync-protocol.sh: no dotfiles
  .sort();
const h = createHash("sha256");
for (const f of files) h.update(f + "\0").update(readFileSync(join(root, f))).update("\0");
const hash = h.digest("hex") + "\n";
const file = join(root, "PROTOCOL.sha256");
if (process.argv.includes("--write")) writeFileSync(file, hash);
else if (readFileSync(file, "utf8") !== hash) {
  console.error(`protocol/ differs from its PROTOCOL.sha256 (${files.length} files hashed to ${hash.trim()}).\n` +
    "Edit protocol/ only in KopumiMacOs, then run KopumiMacOs/scripts/sync-protocol.sh.");
  process.exit(1);
} else console.log("protocol hash ok:", hash.trim());

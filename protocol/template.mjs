// Templates (T47): the reference for Template.swift and Template.kt. Grammar: TEMPLATE.md.
const LETTERS = new Set("yyyy yy MMMM MMM MM M dd d EEEE EEE HH H mm m ss".split(" "));
const MONTHS = "January February March April May June July August September October November December".split(" ");
const DAYS = "Sunday Monday Tuesday Wednesday Thursday Friday Saturday".split(" ");
const points = (s) => [...s].length;

/** Runs of one ASCII letter, and other characters one by one; null with a run not in LETTERS. */
const runs = (format) => {
  const out = format.match(/([A-Za-z])\1*|[^]/gu);
  return out.every((r) => LETTERS.has(r) || !/^[A-Za-z]/.test(r)) ? out : null;
};

const token = (body) => {
  if (["time", "clipboard", "cursor"].includes(body)) return [body];
  let m = /^input:([^=]*)(?:=(.*))?$/su.exec(body);
  if (m) {
    const name = m[1].replace(/^[ \t]+|[ \t]+$/g, "").normalize("NFC"); // Swift: one spelling equals the other
    return name && points(name) <= 32 ? ["input", name, m[2] ?? null] : null;
  }
  m = /^date(?:([+-])([0-9]{1,4})d)?(?::(.+))?$/su.exec(body);
  if (!m || (m[3] && !runs(m[3]))) return null;
  return ["date", m[3] ?? null, (m[1] === "-" ? -1 : 1) * Number(m[2] ?? 0) || 0];
};

/** ["text", s] | ["input", name, default|null] | ["date", format|null, days] | ["time"] | ["clipboard"] | ["cursor"] */
export const parse = (text) => {
  const out = [];
  let plain = "";
  for (let i = 0; i < text.length;) {
    const c = text[i];
    if ((c === "{" || c === "}") && text[i + 1] === c) { plain += c; i += 2; continue; }
    const m = c === "{" ? /^\{([^{}\n\r]*)\}/.exec(text.slice(i)) : null;
    const t = m && token(m[1]);
    if (t) {
      if (plain) out.push(["text", plain]);
      plain = "";
      out.push(t);
    } else plain += m ? m[0] : c;
    i += m ? m[0].length : 1;
  }
  if (plain) out.push(["text", plain]);
  return out;
};

/** What to ask for: [name, default|null], each name once, the first default given counts. */
export const fields = (tokens, clipboard) => {
  const out = new Map();
  for (const t of tokens) {
    const f = t[0] === "input" ? [t[1], t[2]] : t[0] === "clipboard" && clipboard == null ? ["clipboard", null] : null;
    if (f) out.set(f[0], out.get(f[0]) ?? f[1]);
  }
  return [...out];
};

/** The wall clock in `tz` as if it were UTC, `days` calendar days on. */
const date = (format, days, now, tz) => {
  const parts = Object.fromEntries(new Intl.DateTimeFormat("en-US", {
    timeZone: tz, hourCycle: "h23", year: "numeric", month: "numeric", day: "numeric", hour: "numeric", minute: "numeric", second: "numeric",
  }).formatToParts(new Date(now)).map((p) => [p.type, Number(p.value)]));
  const d = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + days, parts.hour, parts.minute, parts.second));
  const two = (n) => String(n).padStart(2, "0");
  const [y, mo, day, h, mi] = [d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate(), d.getUTCHours(), d.getUTCMinutes()];
  const of = {
    yyyy: String(y), yy: two(y % 100), MMMM: MONTHS[mo], MMM: MONTHS[mo].slice(0, 3), MM: two(mo + 1), M: String(mo + 1),
    dd: two(day), d: String(day), EEEE: DAYS[d.getUTCDay()], EEE: DAYS[d.getUTCDay()].slice(0, 3),
    HH: two(h), H: String(h), mm: two(mi), m: String(mi), ss: two(d.getUTCSeconds()),
  };
  return runs(format).map((r) => of[r] ?? r).join("");
};

/** cursor: where the first {cursor} was, in UTF-16 units, or null. */
export const render = (tokens, { inputs = {}, now, tz, clipboard = null }) => {
  const values = { ...Object.fromEntries(fields(tokens, clipboard).map(([n, d]) => [n, d ?? ""])), ...inputs };
  let text = "", cursor = null;
  for (const t of tokens) {
    if (t[0] === "text") text += t[1];
    else if (t[0] === "input") text += values[t[1]];
    else if (t[0] === "date") text += date(t[1] ?? "yyyy-MM-dd", t[2], now, tz);
    else if (t[0] === "time") text += date("HH:mm", 0, now, tz);
    else if (t[0] === "clipboard") text += clipboard ?? values.clipboard;
    else cursor ??= text.length;
  }
  return { text, cursor };
};

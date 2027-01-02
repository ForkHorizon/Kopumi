# Search filter grammar (T25)

One grammar for the search box on every platform. The contract is
`vectors/search-grammar.json`: the Mac (`Search.swift`) and Android (`Search.kt`) parsers and
suggestion functions must pass every case in it. Change the vectors and both implementations
together.

## Tokens

The query is split on whitespace. Operators and values are case-insensitive. A token that is a
filter is removed from the free text; every other token stays free text, unchanged and in order
(joined by one space).

| Token | Filter |
|---|---|
| `type:<kind>` | clips of that kind (aliases below) |
| `app:<text>` | `sourceApp` contains `<text>` (case-insensitive). The Mac also matches the app's display name, so `app:calendar` finds `com.apple.iCal`. Values are lowercased; `%` and `_` are literal. |
| `from:<text>` | **Mac only for now (T33).** The clip's source (`meta.srcLabel`, `meta.src` or `meta.srcTitle`, see SYNC.md) contains `<text>` (case-insensitive): `from:github`. Lowercased; `%` and `_` are literal. On Android it is free text until it shows sources, so the shared vectors have no `from:` case. |
| `today`, `is:today` | last used today (local calendar day) |
| `yesterday`, `is:yesterday` | last used yesterday (local calendar day) |
| `week`, `is:week` | last used in the last 7 local calendar days, today included |
| `pinned`, `is:pinned` | pinned clips |
| `;`, `;<text>` | **named pins only (T47)**: the `;` is dropped, `<text>` stays in the free text, and all of the free text is looked up in the pins' names instead of the clips. |
| `-<filter>` | the filter negated: `-type:image`, `-app:slack`, `-pinned`, `-today`, `-week` |

Kinds and their aliases (`type:<alias>`):

| Kind | Aliases |
|---|---|
| `image` | `image`, `images`, `img`, `picture` |
| `url` | `url`, `urls`, `link`, `links` |
| `files` | `files`, `file` |
| `email` | `email`, `emails` |
| `phone` | `phone`, `phones` |
| `color` | `color`, `colors` |
| `table` | `table`, `tables` |
| `json`, `code`, `address`, `date`, `text`, `otp` | the kind name only |

Rules:

- **Unknown stays text.** An unknown operator or value is free text: `type:bogus`, `foo:bar`,
  `app:` with no value. A search must never come back empty only because a filter word was not
  understood.
- **Implicit kind never overrides a `type:` filter** already on (a pill, chip or typed token).
- **Bare words are filters.** `today`, `yesterday`, `week` and `pinned` on their own are filters, like
  their `is:` forms. To search for the word itself, quote it: `"today"`. Any token that starts with
  `"` is free text as typed.
- **`week` came later (A4).** An older app searches for the word instead. No query is ever synced, so
  nothing else depends on it.
- **Negation.** `-` negates only a filter token. A bare `-word` (or `-`, `--pinned`, `-"x"`) stays
  free text.
- **Repeats.** For `type:`, `app:`, `-app:`, `from:`, `-from:`, the day (`today`, `yesterday` or
  `week`), the negated day and `pinned` the last token wins. `-type:` tokens add up (any number of kinds can be excluded).
- **`;` works on any token** (so also after a pill), has no negation, and what follows it is never a filter: `;pinned` looks for a
  pin called "pinned".
- **`from:` is where a clip was copied** (T33), not the device it came from: device filters (T39)
  need another word.
- **Time column.** Days use `lastUsedAt` (the time a clip was last copied or pasted), in the
  device's local time zone: today is `lastUsedAt >= local midnight`, yesterday is
  `midnight yesterday <= lastUsedAt < midnight today`, and week is `lastUsedAt >=` the local midnight
  that began the day 6 calendar days before today, with no end. Go back by calendar days, never by
  24-hour steps (daylight saving). Note that T27's timeline deliberately uses
  `copiedAt` instead.
- **App ids differ by platform.** The Mac stores bundle ids (`com.apple.Safari`), Android stores
  package names, or a referrer host for shares. Display names are local only. Ids are not unified.

## Named pins (T47)

A pin may have a name (SYNC.md, `name`). Names and the free text are compared in search normal form (`norm` in
`search.json`).

- **Named pins only (`;`)**: names that contain the free text (all of them without any), with the other filters. Order: the
  same name, then names that start with it, then the others; within the last two the shortest name (code points) first;
  ties by `lastUsedAt`, latest first. No clip text and no meaning is searched.
- **Any other query without filters**: pins whose name equals the free text, or starts with it from 2 characters on, come
  first, in the same order, above every other result.

## Implicit kind

When the **whole** query is one kind name or alias (`images`, `links`, `code`) **and** the word
search finds nothing, the app searches that kind instead and shows it as an "auto" filter. One
Backspace (Mac) or one tap on the filter removes it and shows the word search again. It never fires
when the word search has hits.

## Facets and suggestions

`facets()` is one `GROUP BY` over the visible clips, read when the panel or screen opens (not per
keystroke): count per kind, the top 8 `sourceApp` values by count (ties by id), the pinned count,
and the today count.

`suggestions(lastToken, facets)` turns the last typed token into at most 4 filters. Only facets
with a count above 0 are offered. `lastToken` is lowercased; tokens shorter than 2 characters or
starting with `"` or `-` give nothing.

1. `type:<v>`: kinds whose name or an alias starts with `<v>` (all kinds for `type:`).
2. `app:<v>`: apps whose id or display name contains `<v>` (all top apps for `app:`).
3. Any other token gives, in this order, every group whose keyword starts with the token:
   - `type:`: all kinds;
   - `app:`: all top apps;
   - `pinned` or `is:pinned`: Pinned;
   - `today` or `is:today`: Today.

   `yesterday` and `week` are never suggested: there is no count for them.

Kinds are ordered by count (descending), then kind name. Apps keep the facet order.
Each suggestion has a label and the filter token it adds:

| Suggestion | Label | Token |
|---|---|---|
| kind | `Type: <Label> (<n>)` | `type:<kind>` |
| app | `App: <display name or id> (<n>)` | `app:<id, lowercased>` |
| pinned | `Pinned (<n>)` | `pinned` |
| today | `Today (<n>)` | `today` |

Kind labels: text Text, url Link, email Email, phone Phone, address Address, date Date,
color Color, json JSON, code Code, table Table, image Image, files Files, otp One-time code.

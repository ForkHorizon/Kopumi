# Templates (T47)

A clip whose record has `template: true` (SYNC.md) is filled in when it is pasted, inserted or copied from
Kopumi. Every other clip is always used as it is, whatever braces it holds. The filled text is never stored or
synced. Reference: `template.mjs`; every app must match `vectors/template.json`.

## Placeholders

| | Becomes |
|---|---|
| `{input:Name}` | What the user types for "Name"; the same name twice is asked once. |
| `{input:Name=text}` | The same, with `text` when nothing else is known. The first default given for a name counts. |
| `{date}` | Today, `yyyy-MM-dd`. |
| `{date:FORMAT}` | Today in that format. |
| `{date+7d}`, `{date-1d}`, `{date+7d:FORMAT}` | That many calendar days (1 to 4 digits) from today. |
| `{time}` | Now, `HH:mm`. |
| `{clipboard}` | The newest text clip that is neither a secret nor a template. None: asked for, as the field "clipboard". |
| `{cursor}` | Nothing. The cursor goes where the first one was, when the app can put it there. |

- This list is fixed. Anything else in braces stays as it is: `{x}`, `{Date}`, `{input:}`, `{date+1w}`.
- `{{` is `{` and `}}` is `}`, read from left to right: `{{date}}` gives `{date}`.
- A placeholder ends at the first `}` and has no `{` or line break in it. Its words are lower case, with no
  spaces around them. A name has no `=`, loses the spaces around it, is
  normalized (NFC) and then has at most 32 code points.
- What the user types (and `{clipboard}`) goes in as it is and is not read as a template again.

## Formats

`yyyy yy`, `MMMM MMM MM M`, `dd d`, `EEEE EEE`, `HH H`, `mm m`, `ss`: as in Unicode's date patterns, names in
English. Any other ASCII letter (or a different count) makes the whole placeholder unknown; other characters stand for
themselves. Dates use the device's time zone; days are counted on the calendar, so a
clock change in between doesn't matter.

## On each device only

What a field was last filled with is kept in `kv` under `tpl:<clip id>:<name>`, on that device, never synced, never when it
looks like a secret, and is deleted with the clip.

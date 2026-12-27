# Kopumi pricing policy

Status: approved 2026-12-27. Nothing is for sale yet, and there is no licence or billing code in any Kopumi app or in the relay.

## Principles

1. **Free core.** Everything Kopumi does on your own devices today is free, and so is sync through a relay you run yourself.
2. **One-time Pro.** Extras that cost us nothing to run are bought once. No subscription, no expiry. A subscription needs a running cost behind it, and an app on your Mac has none.
3. **Free features never move to paid.** If a feature was free in any public release, it stays free.
4. **The hosted relay is cost-plus.** It is the only part with a running cost, so it is the only part that may have a recurring price. Before it costs anything we publish what it costs to run, and Settings → Sync shows what you use.
5. **Leaving takes one step.** On the Mac and on Android, Settings → Sync → Move to Another Relay moves your history to any other relay and, once everything has arrived, deletes your account on the old one. Your history is always on your own devices.
6. **Degrade gently.** Kopumi never stops working because of a payment:
   - A licence check never blocks or delays copying, pasting, the history or sync, and never needs the network. If a check fails, the last known state counts.
   - A lapsed hosted plan falls back to a small text-only quota. New pictures and files are refused with a clear message. Records already on the relay are not deleted because of it.
   - Local history is never touched.
7. **Early purchases are honoured.** What you bought stays yours if prices, plans or the way Kopumi is distributed change.

## Free forever

**On the Mac**
- Copy capture, the whole history, pins, and storage and age limits you choose yourself
- The hold-⌘V panel: search by words and by meaning, filters, previews, suggestions
- Context-aware paste, the paste queue, undo, link cleaning, terminal paste safety
- Hold-⌘C actions, text and codes read from pictures
- AI actions on this Mac, AI actions through your own command-line tool, and actions you write yourself
- Agent access (MCP)
- Secret detection, ignored apps, pause and every other privacy control

**On Android**
- History, search, pins, the Kopumi Keyboard, sharing, quick save and every way of capturing copies

**On iPhone**
- History, search, the keyboard and sharing
- Notifications for clips sent from the Mac, where the relay can send them: Apple only accepts them from the app's developer, so that is our relay. Through a relay you run, those clips arrive with the next sync instead.

**Sync**
- End-to-end encrypted sync of text, pictures and files between all your devices, with any relay you or someone you trust runs
- Adding and removing devices, changing the sync key, moving to another relay
- The relay itself: `node server.mjs` or Docker, see the [KopumiWeb README](https://github.com/ForkHorizon/KopumiWeb#run-your-own-relay)

## Candidates for Pro

*Proposal: the owner decides.* Only features that don't exist yet can be on this list.

- Templates: pins with fill-in placeholders (T47, phase B). Naming a pin would stay free.
- Fix in place: proofreading a selection where it is (T48)

The price is not decided. macOS has a free clipboard history of its own, so Pro has to be clearly extra, never the core.

## The hosted relay

The relay stores sealed records and pictures for each account. Today every account gets the same space, free, while Kopumi is not public: 50 MB of records, and 150 MB of pictures and files kept for 7 days.

Before a hosted plan has a price, this section gets:

| Cost per year | Amount |
|---|---|
| Server | to be published |
| Backups and monitoring | to be published |
| Domain | to be published |
| Accounts it serves | to be published |

Monitoring and backups come before charging anyone.

### What a payment reveals

A hosted plan has to be linked to a sync account, and we want you to know what that means. The relay would learn one thing: which plan an account id has. Your name, email address and payment details would stay with the payment provider and never reach the relay. The payment provider would know the account id you paid for. Neither can read your clips.

## What we won't do

- Ads, selling data, or telemetry
- Accounts or trials for using the app
- A licence server the app has to reach
- Moving something you already have behind a payment

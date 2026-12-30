// T29: Cloud AI checks: runner, presets and migration, masking, availability and the panel flow.
import Foundation
import KopumiCore

/// Cloud runner plumbing with stand-in commands (no AI is called).
@MainActor
func checkCloud() async throws {
  let echoed = try await CloudAI.run("héllo\nworld", command: "cat")
  precondition(echoed == "héllo\nworld", "stdin → stdout: \(echoed)")
  // T00 H6 / T29: a prompt far over the pipe buffer, to a CLI that answers while still reading.
  // A deadlock would hit the 60 s limit and throw.
  let big = String(repeating: "0123456789abcdef", count: 9_375)  // 150,000 characters
  let bigEcho = try await CloudAI.run(big, command: "cat", within: .seconds(60))
  precondition(bigEcho == big, "150k")
  // T29: over 200,000 characters is refused before anything starts (`touch` would leave a file).
  let marker = NSTemporaryDirectory() + "kopumi-cap-\(UUID())"
  for size in [CloudAI.maxCharacters + 1, 1_000_000] {
    do {
      _ = try await CloudAI.run(String(repeating: "x", count: size), command: "touch \(marker)")
      preconditionFailure("\(size) characters should be refused")
    } catch {
      precondition(error.localizedDescription.contains("Too long to send"), "\(error)")
    }
  }
  precondition(!FileManager.default.fileExists(atPath: marker), "the cap spawns nothing")
  for (command, expect) in [("exit 3", "exit 3"), ("kopumi-no-such-cli-xyz", "Is it installed?")] {
    do {
      _ = try await CloudAI.run("x", command: command)
      preconditionFailure("\(command) should fail")
    } catch {
      precondition(error.localizedDescription.contains(expect), "\(command): \(error)")
    }
  }
  // T29: stderr lines arrive while the CLI runs (the panel's live line), and `within` limits it.
  let (lines, sink) = AsyncStream<String>.makeStream()
  _ = try await CloudAI.run(
    "x", command: #"/bin/sh -c 'echo one >&2; sleep 0.2; echo two >&2; cat'"#,
    onStderr: { sink.yield($0) })
  sink.finish()
  var got: [String] = []
  for await l in lines { got.append(l) }
  precondition(got.last == "two" && got.contains("one"), "stderr lines \(got)")
  do {
    _ = try await CloudAI.run("x", command: "sleep 30", within: .seconds(1))
    preconditionFailure("the limit stops it")
  } catch {
    precondition(error.localizedDescription.contains("took longer"), "\(error)")
  }
  let started = ContinuousClock.now
  let slow = Task { try await CloudAI.run("x", command: "sleep 30") }
  try await Task.sleep(for: .milliseconds(300))
  slow.cancel()
  let outcome = await slow.result
  // well under the CLI's 30 s, with room for a busy Mac
  precondition(ContinuousClock.now - started < .seconds(20), "cancel must kill the CLI")
  if case .success = outcome { preconditionFailure("cancelled run must throw") }
  _ = await CloudAI.detectInstalled()  // returns (5 s limit per CLI); which ones exist varies
  checkRedactor()
  checkCloudPresets()
  try await checkCloudPanel()
  print("cloud checks passed")
}

/// T29: hardened presets, the old Claude preset's migration, custom commands.
private func checkCloudPresets() {
  let claude = CloudAI.presets[1].command
  precondition(
    claude.contains(#"--tools """#) && claude.contains("--strict-mcp-config"), "tool lockdown")
  precondition(CloudAI.presets[0].command.contains("--sandbox read-only --ephemeral"), "codex")
  let suite = "kopumi-check-cloud"
  let d = UserDefaults(suiteName: suite)!
  defer { d.removePersistentDomain(forName: suite) }
  d.set(CloudAI.oldClaudeCommand, forKey: CloudAI.commandKey)
  CloudAI.migrate(d)
  precondition(d.string(forKey: CloudAI.commandKey) == claude, "old Claude preset migrated")
  d.set("claude -p --model opus", forKey: CloudAI.commandKey)
  CloudAI.migrate(d)
  precondition(d.string(forKey: CloudAI.commandKey) == "claude -p --model opus", "custom kept")
  precondition(CloudAI.isCustom("claude -p --model opus") && !CloudAI.isCustom(claude))
  precondition(!CloudAI.isCustom("") && CloudAI.executable("FOO=1 claude -p") == "claude")
}

/// T29: secrets become stable ⟦SECRET_n⟧ placeholders and come back.
private func checkRedactor() {
  let key = "sk-" + String(repeating: "aB3dE5fG", count: 4)
  let gh = "ghp_" + String(repeating: "Q8zTr2mV", count: 5)
  let card = "4111 1111 1111 1111"
  let text = "key \(key) and \(gh), card \(card); again \(key)."
  let (masked, map) = Redactor.mask(text)
  precondition(
    masked == "key ⟦SECRET_1⟧ and ⟦SECRET_2⟧, card ⟦SECRET_3⟧; again ⟦SECRET_1⟧.", masked)
  precondition(map.count == 3 && Redactor.unmask(masked, map) == text, "round trip")
  precondition(Redactor.mask("plain words, 2024, 4111 1111 1111 1112").map.isEmpty, "no secrets")
  let pem = "a\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow\n-----END RSA PRIVATE KEY-----\nb"
  precondition(Redactor.mask(pem).masked == "a\n⟦SECRET_1⟧\nb", "a whole private key")
  let cut = "a\n-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA"  // copied without its END line
  precondition(Redactor.mask(cut).masked == "a\n⟦SECRET_1⟧", "a cut-off key's body")
  let keyed = "config: api_key=Q9vT2mXr8LpN4sKw7YbC3dF6 done"  // a value known only by its name
  precondition(Redactor.mask(keyed).masked == "config: api_key=⟦SECRET_1⟧ done", "keyed value")
  precondition(CloudAI.prompt(task: "t", text: masked).contains("placeholder exactly"))
}

/// Availability, per-clip badges, consent and masking through the panel model.
@MainActor
private func checkCloudPanel() async throws {
  let saved = UserDefaults.standard.string(forKey: CloudAI.commandKey)
  defer { UserDefaults.standard.set(saved, forKey: CloudAI.commandKey) }
  // Fresh install: cloud is off until the user picks a CLI.
  UserDefaults.standard.removeObject(forKey: CloudAI.commandKey)
  precondition(CloudAI.command == "" && !CloudAI.isEnabled, "cloud off by default")
  let text = Clip(id: "c", kind: .text, text: "hi", sensitive: false)
  let long = Clip(
    id: "l", kind: .text, text: String(repeating: "long text ", count: 700), sensitive: false)
  precondition(!ClipAction.available(for: text).contains { $0.id.hasPrefix("cloud.") }, "off")
  let fix = ClipAction.all.first { $0.id == "fix" }!
  let pretty = ClipAction.all.first { $0.id == "json.pretty" }!
  precondition(fix.badge(for: text) == "On-device" && pretty.badge(for: text) == nil)
  precondition(fix.badge(for: long)?.hasPrefix("Too long for on-device") == true)
  precondition(fix.isDisabled(for: long) && !fix.isDisabled(for: text), "too long, no CLI")
  // A command whose program isn't installed: still no cloud actions (no exit 127 on a click).
  CloudAI.command = "kopumi-no-such-cli-xyz --flag"
  let missing = await CloudAI.check(CloudAI.command)
  precondition(!missing, "missing CLI")
  precondition(!ClipAction.available(for: text).contains { $0.id.hasPrefix("cloud.") }, "missing")
  precondition(fix.isDisabled(for: long), "a missing CLI can't take long text")
  CloudAI.command = "cat"
  // A lookup cancelled before it answers isn't cached as "not installed" (Settings closing).
  CloudAI.found["cat"] = nil
  let cancelled = Task { await CloudAI.check("cat") }
  cancelled.cancel()
  _ = await cancelled.value
  precondition(CloudAI.found["cat"] == nil, "a cancelled lookup caches nothing")
  // Not looked up yet: hidden, and `isReady` starts the lookup itself.
  precondition(!CloudAI.isReady, "unknown = hidden")
  for _ in 0..<200 where !CloudAI.isReady { try await Task.sleep(for: .milliseconds(50)) }
  precondition(CloudAI.isReady, "the lazy lookup found cat")
  let cat = await CloudAI.check("cat")
  precondition(cat, "cat is installed")
  let summarize = ClipAction.available(for: text).first { $0.id == "cloud.summarize" }
  precondition(summarize?.badge(for: text) == "cat ↗", "cloud badge")
  precondition(fix.badge(for: long) == "cat ↗" && !fix.isDisabled(for: long), "escalates, asks")
  let secret = Clip(id: "s", kind: .text, text: "sk-x", sensitive: true)
  precondition(
    ClipAction.available(for: secret).map(\.id) == ["secret.once", "secret.forget"],
    "secrets never get an action that reads them")

  let path = NSTemporaryDirectory() + "kopumi-cloud-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let store = try Store(path: path, deviceId: "mac")
  try store.upsert(textClip(String(repeating: "long text ", count: 700)))
  let model = PanelModel(store: store, embedder: Embedder())
  model.refresh()
  try await checkEscalation(model)
  try await checkMaskedSend(store, model)
}

/// Too long for on-device: always asks, even with consent stored for that action.
@MainActor
private func checkEscalation(_ model: PanelModel) async throws {
  guard
    let i = model.actions.firstIndex(where: {
      if case .onDevice = $0.engine { true } else { false }
    })
  else { preconditionFailure("an on-device action") }
  let consentKey = "cloudConsent.cat.\(model.actions[i].id)"
  defer { UserDefaults.standard.removeObject(forKey: consentKey) }
  CloudAI.grantConsent(model.actions[i].id)
  model.runAction(i)
  precondition(
    model.consent?.escalated?.contains("7000 characters") == true && model.running == nil,
    "escalation asks")
  CloudAI.command = ""
  _ = model.back()
  model.runAction(i)
  precondition(
    model.consent == nil && model.error?.contains("Too long") == true, "no cloud: an error")
  _ = model.back()
  precondition(CloudAI.prompt(task: "T1", text: "X2").contains("Task: T1\n\nText:\nX2"))
}

/// The CLI sees ⟦SECRET_1⟧, never the key; the result has the key back; the UI counts it.
@MainActor
private func checkMaskedSend(_ store: Store, _ model: PanelModel) async throws {
  let seen = NSTemporaryDirectory() + "kopumi-seen-\(UUID())"
  defer { try? FileManager.default.removeItem(atPath: seen) }
  CloudAI.command = "tee \(seen)"
  let tee = await CloudAI.check(CloudAI.command)
  precondition(tee, "tee is installed")
  let key = "sk-" + String(repeating: "Zy9Xw8Vu", count: 4)
  try store.upsert(textClip("please summarize: the key is \(key), thanks"))  // not marked secret
  model.refresh()
  model.selection = model.clips.firstIndex { $0.text?.contains(key) == true }!
  let i = model.actions.firstIndex { $0.id == "cloud.summarize" }!
  let consentKey = "cloudConsent.\(CloudAI.command).cloud.summarize"
  defer { UserDefaults.standard.removeObject(forKey: consentKey) }
  for unmasked in [false, true] {
    UserDefaults.standard.removeObject(forKey: consentKey)  // "Send unmasked" is in the sheet only
    model.runAction(i)
    guard let c = model.consent else { preconditionFailure("first use asks") }
    precondition(c.secrets.count == 1 && !c.masked.contains(key) && c.plain.contains(key))
    model.confirmCloud(unmasked: unmasked)
    precondition(model.cloudRun?.masked == (unmasked ? 0 : 1), "the running line counts it")
    precondition(model.cloudRun?.characters == (unmasked ? c.plain : c.masked).count)
    for _ in 0..<200 where model.running != nil { try await Task.sleep(for: .milliseconds(50)) }
    let sent = try String(contentsOfFile: seen, encoding: .utf8)
    precondition(sent.contains(key) == unmasked && sent.contains("⟦SECRET_1⟧") != unmasked, sent)
    precondition(model.result?.contains(key) == true, "restored: \(model.result ?? "nil")")
    _ = model.back()
  }
  model.runAction(i)  // consent given: runs straight away, masked
  precondition(model.consent == nil && model.cloudRun?.masked == 1, "remembered consent")
  _ = model.back()
}

/// T29: the button for a CLI found on this Mac picks its hardened preset and tests that very command.
/// A stand-in runs it: no CLI is started.
@MainActor
func checkDetectedCLI() async throws {
  let model = SettingsModel()
  var ran: [String] = []
  model.run = {
    ran.append($0)
    return "OK"
  }
  let found = CloudAI.found
  defer { CloudAI.found = found }
  var command = ""
  let (name, preset) = CloudAI.presets[1]
  model.pick(name, into: &command)
  precondition(model.offered.isEmpty && command.isEmpty && ran.isEmpty, "not on this Mac")
  model.detected = [name]
  precondition(model.offered.map(\.name) == [name], "only what was found")
  model.pick(name, into: &command)
  precondition(command == preset && model.testing, "the hardened preset")
  for _ in 0..<3000 where model.testing { try await Task.sleep(for: .milliseconds(10)) }
  precondition(ran == [preset] && model.testResult?.contains("OK") == true, "tested as saved")
}

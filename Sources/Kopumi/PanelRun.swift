// Running a clip action: built-in transforms and prompts, and T44's own: chains of local steps with
// an optional prompt, "Ask…", saving an Ask as an action, "Retry in <CLI>". Kept out of
// PanelModel.swift so it stays small.
import AppKit
import KopumiCore

/// The text a prompt gets: as it is, and with its secrets masked for a cloud CLI.
struct PromptText: Sendable {
  let plain: String
  /// nil: the steps only work with the secrets in the text, so it can't go to a CLI.
  let masked: String?
  let secrets: [String: String]  // ⟦SECRET_n⟧ → value

  init(_ text: String) {
    plain = text
    let m = Redactor.mask(text)
    (masked, secrets) = (m.masked, m.map)
  }

  /// `text` through the steps. For a CLI the secrets are masked before the steps (Base64 would hide
  /// them from the mask) and again after (decoding may reveal one).
  init(_ text: String, steps: [Step]) throws {
    let first = PromptText(text)
    guard !steps.isEmpty else {
      self = first
      return
    }
    plain = try LocalSteps.run(steps, text)
    let out = first.secrets.isEmpty ? plain : try? LocalSteps.run(steps, first.masked ?? "")
    let again = out.map { Redactor.mask($0, known: first.secrets) }
    (masked, secrets) = (again?.masked, again?.map ?? [:])
  }

  /// Off the main thread; cancelling the caller stops it.
  @concurrent static func make(_ text: String, steps: [Step]) async throws -> PromptText {
    try PromptText(text, steps: steps)
  }
}

/// The action the result on screen comes from.
struct RanAction {
  let action: ClipAction
  var ai: ActionFile.AI?
  var text: PromptText?
}

/// T44: the Ask field, and the form that saves an Ask.
struct SkillState {
  struct Form {
    var name: String
    var kinds: Set<ClipKind>
    let ai: ActionFile.AI
    var error: String?
  }
  var ask = ""
  var form: Form?
  var saved: String?  // the name it was just saved under
  /// How often each prompt was asked since launch.
  var asked: [String: Int] = [:]
}

extension PanelModel {
  /// `actionSelection` on the Ask row, above the numbered actions.
  static let askRow = -1

  func runAction(_ index: Int? = nil) {
    if let index {
      actionSelection = index
      focus = .actions
    }
    guard let clip = selected, actions.indices.contains(actionSelection) else { return }
    let action = actions[actionSelection]
    countAction(action, clip)
    ran = nil
    if runSpecial(action, clip) { return }  // T30, T32, T34 (CopyActions.swift)
    run(action, clip)
  }

  private func run(_ action: ClipAction, _ clip: Clip) {
    resetAction()  // an older answer never stands beside this action
    guard let text = clip.text else { return }
    actionClip = clip.id
    ran = RanAction(action: action)
    diffSource = action.diffable ? text : nil
    switch action.engine {
    case .local(let transform):
      finish(
        action.id == ClipAction.linkId ? markdownLink(clip) : transform(text),
        else: "Couldn't apply “\(action.title)” to this clip.")
    case .onDevice(let task): prompt(action, .init(engine: .onDevice, prompt: task), .init(text))
    case .cloud(let task): prompt(action, .init(engine: .cloud, prompt: task), .init(text))
    case .chain(let steps, let ai): runChain(action, steps, ai, text)
    }
  }

  /// The local steps, at once when they are quick, else off the main thread; then the prompt.
  private func runChain(
    _ action: ClipAction, _ steps: [Step], _ ai: ActionFile.AI?, _ text: String
  ) {
    if ai != nil { diffSource = text }
    guard LocalSteps.isInstant(steps, text) else {
      let work = { @MainActor @Sendable [self] () async throws -> String? in
        let ready = try await PromptText.make(text, steps: steps)
        guard let ai else { return ready.plain }
        try Task.checkCancellation()  // Esc or another clip meanwhile
        prompt(action, ai, ready)
        return nil  // the prompt has its own run, or asks first
      }
      return start(action.title, describe: { $0.localizedDescription }, work)
    }
    do {
      if let ai {
        prompt(action, ai, try PromptText(text, steps: steps))
      } else {
        finish(try LocalSteps.run(steps, text), else: "")
      }
    } catch {
      finish(nil, else: error.localizedDescription)
    }
  }

  private func prompt(_ action: ClipAction, _ ai: ActionFile.AI, _ text: PromptText) {
    ran = RanAction(action: action, ai: ai, text: text)
    guard ai.engine == .onDevice else { return askCloud(action, text, compose: cloudPrompt(ai)) }
    // Longer text may go to the cloud CLI, but only after asking every time (consent for this
    // action was given for on-device, not for the cloud). Never silently (T00 H6, T29).
    let count = text.plain.count
    guard count > OnDeviceAI.maxCharacters else {
      let p = composePrompt(ai.prompt, text: text.plain, vars: promptVars)
      return runOnDevice(action.title, prompt: p.task + (p.text.map { "\n\nText:\n" + $0 } ?? ""))
    }
    guard CloudAI.isReady else {
      return finish(
        nil, else: "Too long for on-device AI (\(count) characters). Enable a CLI or trim.")
    }
    askCloud(
      action, text,
      escalated: "Too long for on-device AI (\(count) characters). Send to \(CloudAI.name)?",
      compose: cloudPrompt(ai))
  }

  private func cloudPrompt(_ ai: ActionFile.AI) -> (String) -> String {
    let vars = promptVars
    return {
      let p = composePrompt(ai.prompt, text: $0, vars: vars)
      return CloudAI.prompt(task: p.task, text: p.text)
    }
  }

  private var promptVars: [String: String] {
    ["app": targetName ?? "", "lang": ClipAction.preferredLanguage, "date": isoDay()]
  }

  private func runOnDevice(_ title: String, prompt: String) {
    let seam = onDeviceSeam
    if seam == nil, let why = OnDeviceAI.unavailableReason { return finish(nil, else: why) }
    start(title, describe: OnDeviceAI.describe) {
      if let seam { return try await seam(prompt) }
      return try await OnDeviceAI.respond(
        instructions: OnDeviceAI.actionInstructions, prompt: prompt)
    }
  }

  // MARK: Retry in the CLI

  /// The on-device answer (or its failure) on screen can be tried again in the CLI.
  var canRetry: Bool {
    ran?.ai?.engine == .onDevice && cloudRun == nil && consent == nil && running == nil
      && (result != nil || error != nil) && ran?.text?.masked != nil && CloudAI.isReady
  }

  /// ⌘R. Always asks: the action was allowed on this Mac only.
  func retryInCloud() -> Bool {
    guard canRetry, let r = ran, let ai = r.ai, let text = r.text else { return false }
    askCloud(
      r.action, text, escalated: "Try “\(r.action.title)” again with \(CloudAI.name)?",
      compose: cloudPrompt(ai))
    return true
  }

  // MARK: Ask…

  /// The Ask row shows for clips whose text a prompt can work on.
  var canAsk: Bool { demo == nil && selected.map(Self.canAsk) == true }

  static func canAsk(_ c: Clip) -> Bool {
    let kinds: Set<ClipKind> = [.text, .code, .json, .table, .url, .email]
    return !c.sensitive && c.text != nil && kinds.contains(c.kind)
  }

  /// ⌫, ⌘V and digits belong to the Ask field or the save form, not to the history.
  var typesText: Bool {
    skill.form != nil || pin.rename != nil || pin.form != nil
      || (focus == .actions && canAsk && (!skill.ask.isEmpty || actionSelection == Self.askRow))
  }

  /// Typing goes to the Ask row whichever action is highlighted. A new question drops the last
  /// answer (or stops it), so ↩ asks instead of pasting that.
  func setAsk(_ s: String) {
    guard s != skill.ask else { return }
    if running != nil || result != nil || error != nil || consent != nil || note != nil {
      resetAction()
    }
    skill.ask = s
    if !s.isEmpty { (focus, actionSelection) = (.actions, Self.askRow) }
  }

  /// Entering the actions: an empty Ask, and the first action highlighted (⇥↩ runs it).
  func enterActions() {
    skill.ask = ""
    focus = .actions
    actionSelection = actions.isEmpty ? Self.askRow : 0
  }

  /// ↩ on the Ask row: on this Mac; ⌥↩: in the CLI.
  func runAsk(cloud: Bool) {
    let prompt = skill.ask.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty, canAsk, let clip = selected else { return }
    guard !cloud || CloudAI.isReady else {
      return finish(nil, else: "Choose a CLI in Settings → Cloud AI first.")
    }
    skill.asked[prompt, default: 0] += 1
    let ai = ActionFile.AI(engine: cloud ? .cloud : .onDevice, prompt: prompt)
    run(
      ClipAction(
        id: ClipAction.askId, title: String(prompt.prefix(60)), symbol: "sparkles",
        kinds: [clip.kind], engine: .chain([], ai)), clip)
  }

  // MARK: Save as action

  var canSaveAsk: Bool { result != nil && ran?.action.id == ClipAction.askId && skill.saved == nil }

  /// "Save as action?" from the second time on.
  var offersSave: Bool {
    canSaveAsk && ran?.ai.map { skill.asked[$0.prompt, default: 0] >= 2 } == true
  }

  /// ⌘S on an Ask's result: name, kinds and engine filled in.
  func startSave() -> Bool {
    guard skill.form == nil, canSaveAsk, let clip = selected, var ai = ran?.ai else { return false }
    if cloudRun != nil { ai.engine = .cloud }  // it was too long for this Mac, or retried
    skill.form = .init(
      name: String(ai.prompt.prefix(40)).capitalizedFirst, kinds: [clip.kind], ai: ai)
    return true
  }

  func confirmSave() {
    guard let f = skill.form else { return }
    let name = f.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !f.kinds.isEmpty else { return }  // the form says what's missing
    do {
      try UserActions.shared.add(
        ActionFile(
          id: name, name: name, kinds: f.kinds.sorted { $0.rawValue < $1.rawValue }, ai: f.ai))
      skill.form = nil
      skill.saved = name
      loadCatalog()
    } catch {
      skill.form?.error = "Couldn't save the action: " + error.localizedDescription
    }
  }

  // MARK: Which actions, in what order

  /// The user's files, what's hidden and the usage as of now. Once per opening (and after a save),
  /// so rows never move under the user.
  func loadCatalog() {
    let wipes = ActionUsage.wipes.load(ordering: .relaxed)
    if wipes != usageWipes { (usage, usageWipes) = (ActionUsage(), wipes) }
    catalog = UserActions.shared.catalog
    catalog.usage = usage
  }

  private func countAction(_ action: ClipAction, _ clip: Clip) {
    // like learn() (T24): nothing is recorded with that switch off, or into a password field
    guard !clip.sensitive, Prefs.suggestions, !secureField else { return }
    let (app, now) = (targetBundle ?? "", nowMs())
    usage.add(action.id, kind: clip.kind, app: app, now: now)  // shown from the next opening on
    try? store.countAction(action.id, kind: clip.kind, app: app, now: now)
  }

  // MARK: Output

  /// ↩ on a result of an action with its own output; false: the normal paste.
  func deliver() -> Bool {
    switch ran?.action.output {
    case .copy: copyResult()
    case .clip:
      guard saveResult() != nil else { return true }
      close()
      if postPaste { Toast.show(text: "Saved to history") }
    case .paste, nil: return false
    }
    return true
  }

  /// What ↩ does with the result, for the hint bar.
  var resultHint: String {
    switch ran?.action.output {
    case .copy: "Copy result"
    case .clip: "Save as clip"
    case .paste, nil:
      justCopied.moved ? "Copy result" : replaces ? "Replace selection" : "Paste result"
    }
  }

  /// ⌘⇧1–9: runs action N of the list, also with the clips focused. Where ⇧ is needed to type a digit
  /// (AZERTY) the chord stays ⌘N, the quick paste.
  func actionChord(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ chars: String) -> Bool {
    guard let n = Self.digitRow.firstIndex(of: code), Int(chars) == nil,
      flags.isSuperset(of: [.command, .shift]), flags.isDisjoint(with: [.option, .control])
    else { return false }
    if running == nil, consent == nil, skill.form == nil, actions.indices.contains(n) {
      runAction(n)
    }
    return true
  }
}

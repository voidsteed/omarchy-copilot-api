import QtQuick
import Quickshell
import Quickshell.Io

// State layer for the Copilot Proxy panel.
//
// Every fact the panel draws arrives through `omarchy-copilot-proxy status`,
// which folds systemd state, a liveness probe, the proxy's model catalog, and
// the current Claude/Codex wiring into one JSON document. Keeping the
// shelling-out here means the panel is a pure function of `snapshot`, and the
// side-effecting commands all funnel through one place that knows how to
// serialize them.
//
// Quota is the one exception: it is fetched straight from the proxy's /usage,
// because it changes on its own schedule and a failed quota call should not
// invalidate everything else the status poll just learned.
Item {
  id: root
  visible: false

  property var settings: ({})

  // The bar hands the widget its shell.json entry, and writing back through
  // the shell is what makes a choice made in the panel outlive the session.
  // Null when the widget is hosted somewhere that cannot persist, in which
  // case selections still apply — they just do not stick.
  property QtObject bar: null

  function setting(name, fallback) {
    var current = pendingSettings || settings
    var value = current ? current[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  // Keep the local value available while Omarchy reloads the widget settings.
  function persistSetting(name, value) {
    var next = Object.assign({}, root.pendingSettings || root.settings)
    next[name] = value
    pendingSettings = next
    if (bar && bar.shell && typeof bar.shell.updateEntryInline === "function") {
      bar.shell.updateEntryInline(root.moduleId, next)
    }
  }

  property var pendingSettings: null
  onSettingsChanged: pendingSettings = null

  readonly property string moduleId: "voidsteed.copilot-proxy"

  readonly property int port: Number(setting("port", 4141))
  readonly property string service: String(setting("service", "copilot-proxy-api"))

  // Whether the configured unit name is one systemd would accept. Mirrors
  // valid_service_name() in the helper. The panel builds a shell command
  // string around this value for the Logs button, so a name outside the
  // charset is a reason to disable that button rather than to interpolate
  // and hope — systemd's charset has no shell metacharacters in it, which is
  // what makes checking the name sufficient there.
  readonly property bool serviceNameValid: /^[A-Za-z0-9][A-Za-z0-9_.@-]{0,63}$/.test(service)
  readonly property int refreshIntervalSec: Math.max(30, Number(setting("refreshIntervalSec", 300)))
  readonly property string claudeModel: String(setting("claudeModel", "claude-sonnet-5.6[1m]"))
  readonly property string claudeSmallModel: String(setting("claudeSmallModel", "claude-sonnet-5"))
  readonly property string claudeEffort: effortFor(claudeEffortOptions, setting("claudeEffort", "max"), "default")
  readonly property bool claudeUltracode: setting("claudeUltracode", false) === true
  readonly property string codexModel: String(setting("codexModel", "gpt-6.2-sol"))
  readonly property string codexReasoningEffort: effortFor(codexEffortOptions, setting("codexReasoningEffort", "max"), "high")

  // Only needed when the proxy was started with --api-key. Mirrors
  // valid_api_key() in the helper: printable ASCII, no whitespace, so the
  // value cannot terminate the `authorization:` header it is placed in and
  // introduce a second one. An invalid key is dropped rather than sent, which
  // surfaces as the locked state instead of as a malformed request.
  readonly property string apiKey: String(setting("apiKey", ""))
  readonly property bool apiKeyValid: /^[A-Za-z0-9._~+\/=:-]{1,512}$/.test(apiKey)

  // The helper lives next to this file, so a plugin installed anywhere is
  // still able to find its own binary without touching PATH.
  readonly property string helper: {
    var url = String(Qt.resolvedUrl("bin/omarchy-copilot-proxy"))
    return url.indexOf("file://") === 0 ? url.slice(7) : url
  }

  // ------------------------------------------------------------- snapshot

  property var snapshot: null
  property bool everLoaded: false
  property string lastError: ""

  readonly property bool unitInstalled: snapshot ? snapshot.unitInstalled === true : false
  readonly property string activeState: snapshot ? String(snapshot.active || "unknown") : "unknown"
  readonly property bool running: activeState === "active"
  readonly property bool activating: activeState === "activating"
  readonly property bool failed: activeState === "failed"
  readonly property bool reachable: snapshot ? snapshot.reachable === true : false
  readonly property string baseUrl: "http://localhost:" + port
  readonly property bool commandAvailable: !!snapshot && !!snapshot.proxyCommand
  readonly property bool proxyInstalled: commandAvailable || unitInstalled || reachable
  readonly property bool canStartOrStop: unitInstalled || (commandAvailable && hasToken)

  // Whether this machine has ever completed a sign-in, read off the token file
  // rather than asked over HTTP. The proxy resolves its tokens before it binds
  // the port, so an unauthenticated proxy is not a server that answers "no" —
  // it is a server that never starts. The panel has to know the difference
  // before offering to start it.
  readonly property bool hasToken: snapshot ? snapshot.hasToken === true : false

  readonly property var proxyStatus: snapshot ? snapshot.proxy : null

  // Up, but refusing to answer for its models: the proxy was started with
  // --api-key and the helper was not given one. Worth naming as its own state,
  // since the fix is a setting rather than a restart.
  readonly property bool locked: proxyStatus ? proxyStatus.locked === true : false
  readonly property var models: proxyStatus && proxyStatus.modelCatalog ? proxyStatus.modelCatalog : []

  readonly property var claudeClient: snapshot && snapshot.clients ? snapshot.clients.claude : null
  readonly property var codexClient: snapshot && snapshot.clients ? snapshot.clients.codex : null
  readonly property bool claudeWired: claudeClient ? claudeClient.wired === true : false
  readonly property bool codexWired: codexClient ? codexClient.wired === true : false

  // Which client is "the" mode. Both wired at once is legal — they read
  // different files — so the mode is only unambiguous when exactly one is.
  readonly property string mode: {
    if (claudeWired && codexWired) return "both"
    if (claudeWired) return "claude"
    if (codexWired) return "codex"
    return "none"
  }

  // ---------------------------------------------------------------- quota

  // Copilot reports several quota buckets. They share a shape, so they are
  // normalized into one record each and the panel renders whichever exist —
  // a plan that gains or loses a bucket needs no change here.
  function quotaBucket(id, label, snapshot, usage) {
    if (!snapshot) return null
    var entitlement = Number(snapshot.entitlement || 0)
    var remaining = Number(snapshot.remaining || 0)
    var unlimited = snapshot.unlimited === true
    // An unlimited bucket reports zero entitlement, which is not the same as
    // a metered bucket that has run out. Percent is meaningless for it.
    var used = unlimited || !(entitlement > 0) ? 0 : entitlement - remaining
    return {
      id: id,
      label: label,
      unlimited: unlimited,
      entitlement: entitlement,
      remaining: remaining,
      used: used,
      percentUsed: entitlement > 0 ? Math.max(0, Math.min(1, used / entitlement)) : 0,
      creditsUsed: Number(snapshot.credits_used || 0),
      tokenBased: snapshot.token_based_billing === true,
      overagePermitted: snapshot.overage_permitted === true,
      overageCount: Number(snapshot.overage_count || 0)
    }
  }

  readonly property var quotaBuckets: {
    var usage = root.usageRecord
    if (!usage || !usage.quota_snapshots) return []
    var snapshots = usage.quota_snapshots
    var out = []
    // Premium first: it is the one that actually runs out, so it leads.
    var order = [
      { id: "premium_interactions", label: "Premium requests" },
      { id: "chat", label: "Chat" },
      { id: "completions", label: "Completions" }
    ]
    for (var i = 0; i < order.length; i++) {
      var bucket = quotaBucket(order[i].id, order[i].label, snapshots[order[i].id], usage)
      if (bucket) out.push(bucket)
    }
    return out
  }

  // The bucket the meters and the alarm speak for.
  readonly property var quota: {
    var buckets = root.quotaBuckets
    for (var i = 0; i < buckets.length; i++)
      if (buckets[i].id === "premium_interactions") return buckets[i]
    return buckets.length > 0 ? buckets[0] : null
  }

  readonly property string plan: {
    var usage = root.usageRecord
    return usage ? String(usage.copilot_plan || "") : ""
  }

  readonly property string resetDate: {
    var usage = root.usageRecord
    return usage ? String(usage.quota_reset_date || "") : ""
  }

  // Milliseconds until the quota window rolls over. The API gives a date, not
  // a time, so this is midnight local on that date — close enough for "3d".
  readonly property double resetMs: {
    var tick = root.nowMs
    if (root.resetDate === "") return -1
    var parsed = new Date(root.resetDate + "T00:00:00")
    if (isNaN(parsed.getTime())) return -1
    return parsed.getTime() - tick
  }

  // Recomputed on a timer so a panel left open keeps telling the truth.
  property double nowMs: Date.now()

  Timer {
    interval: 60000
    running: true
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  readonly property bool quotaAlarming: !!quota && !quota.unlimited
    && quota.entitlement > 0 && quota.percentUsed >= 0.9

  property var usageRecord: null

  // ------------------------------------------------------------- polling

  Process {
    id: statusProcess
    running: false
    command: root.helperArgs("status")

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyStatus(text)
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (text.trim() !== "") root.lastError = text.trim().slice(0, 512)
    }
  }

  function refresh() {
    if (!statusProcess.running) statusProcess.running = true
  }

  function applyStatus(output) {
    var text = String(output || "").trim()
    if (text === "") return
    try {
      var parsed = JSON.parse(text)
      if (parsed && typeof parsed === "object") {
        root.snapshot = parsed
        root.everLoaded = true
        // A reachable proxy is an authenticated one — it resolves its tokens
        // before it listens — so reachability is the whole precondition for
        // asking about quota. Asking while it is down just logs a connection
        // refusal every poll.
        if (root.reachable && !root.locked) root.refreshUsage()
        else root.usageRecord = null
      }
    } catch (e) {
      console.warn("copilot-proxy", "Ignoring bad status payload", e)
    }
  }

  Process {
    id: usageProcess
    running: false
    // Carries the local API key when one is configured, for the same reason
    // the helper does: /usage sits behind the proxy's optional key gate, and
    // without it a key-protected proxy reports no quota at all.
    command: {
      var argv = ["curl", "-qfsS", "--noproxy", "*", "--max-time", "4", "--max-filesize", "262144"]
      if (root.apiKeyValid) argv = argv.concat(["-H", "authorization: Bearer " + root.apiKey])
      return argv.concat([root.baseUrl + "/usage"])
    }

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyUsage(text)
    }
    // A quota fetch that fails is not worth a visible error: the panel simply
    // shows no meter, and the next poll tries again.
    stderr: StdioCollector { waitForEnd: true }
  }

  function refreshUsage() {
    if (!usageProcess.running) usageProcess.running = true
  }

  function applyUsage(output) {
    var text = String(output || "").trim()
    if (text === "") { root.usageRecord = null; return }
    try {
      var parsed = JSON.parse(text)
      root.usageRecord = (parsed && typeof parsed === "object" && !parsed.error) ? parsed : null
    } catch (e) {
      root.usageRecord = null
    }
  }

  // Poll fast while the service is mid-transition — that resolves in seconds
  // and the panel should not sit on a stale answer — and fall back to the
  // configured interval once things settle.
  readonly property int pollIntervalMs: {
    if (root.activating) return 2000
    return root.refreshIntervalSec * 1000
  }

  Timer {
    interval: root.pollIntervalMs
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  // --------------------------------------------------------- model lists

  // Dropdown options for a client. Copilot advertises embedding models and
  // internal entries that no coding agent can use as its main model, so the
  // list is filtered per client rather than shown raw.
  //
  // A model currently selected but missing from the live list is kept and
  // marked, because silently dropping it would make the dropdown disagree
  // with the config file it is supposed to be showing.
  function modelOptions(kind, selected) {
    var available = root.models || []
    var options = []
    var seen = {}

    for (var i = 0; i < available.length; i++) {
      var entry = available[i]
      if (!modelSuitable(kind, entry) || seen[entry.id]) continue
      var id = entry.id
      seen[id] = true
      options.push({ value: id, label: id, description: modelFamily(id) })
      if (kind === "claude" && entry.context >= 1000000) {
        var longContext = id + "[1m]"
        seen[longContext] = true
        options.push({ value: longContext, label: longContext, description: "1M context window" })
      }
    }

    var current = String(selected || "")
    // The kept-but-missing entry still has to be well-formed. It comes from
    // the persisted setting rather than the live list, which is the one path
    // into this list that does not already pass modelSuitable().
    if (!seen[current] && (kind === "claude" ? validClaudeModelId(current) : validModelId(current))) {
      options.unshift({
        value: current,
        label: current,
        description: available.length > 0 ? "unavailable" : "current"
      })
    }
    return options
  }

  // Claude Code needs an Anthropic-shaped model; Codex drives the Responses
  // API, which the GPT-5 line and everything after it implements. Copilot
  // advertises gpt-4o and gpt-3.5-turbo too, but offering them here would be a
  // list of ways to get a confusing failure rather than a list of choices.
  //
  // The cutoff is a major-version floor, not a `gpt-5` prefix: pinning the
  // literal string meant every model past that line — gpt-6 and later — was
  // silently missing from the dropdown the day it shipped, including one a
  // user could already be running.
  function modelSuitable(kind, entry) {
    var id = entry.id
    // First gate is shape, not suitability: this list arrives from the proxy
    // and a chosen entry is passed through to the helper, which writes it into
    // ~/.codex/config.toml. The helper enforces the same grammar and refuses
    // anything outside it — filtering here too means a malformed id never
    // reaches the dropdown to be chosen in the first place, rather than being
    // offered and then failing at write time.
    if (!validModelId(id)) return false
    if (id.indexOf("embedding") >= 0) return false
    if (id.indexOf("trajectory-") === 0) return false
    if (kind === "claude") return id.indexOf("claude-") === 0
    if (kind === "codex") {
      return Array.isArray(entry.endpoints)
        ? entry.endpoints.indexOf("/responses") >= 0
        : gptMajorVersion(id) >= 5
    }
    return true
  }

  // Major version of a `gpt-<n>` id, or 0 for anything that is not one.
  // Matches `gpt-5`, `gpt-5.5`, `gpt-6-astra`, `gpt-10` — and orders them
  // numerically, so a two-digit major is not mistaken for a smaller one.
  //
  // Azure spells the old GPT-3.5 as `gpt-35-turbo`, where `35` is one number
  // meaning 3.5 rather than a major of thirty-five. That is a closed set of
  // legacy names, so they are listed rather than inferred from shape — a rule
  // like "two digits starting 1-4" would also swallow a real future gpt-10.
  readonly property var dotlessLegacyMajors: ({ "35": true, "45": true })

  function gptMajorVersion(id) {
    var match = /^gpt-(\d+)(?=$|[.-])/.exec(String(id || ""))
    if (!match) return 0
    if (dotlessLegacyMajors[match[1]] === true) return 0
    return Number(match[1])
  }

  // Mirror of valid_model_id() in bin/omarchy-copilot-proxy. Single line, no
  // quotes and no backslashes, so the value cannot terminate the TOML string
  // it is written into or open a key of its own after it.
  function validModelId(id) {
    return /^[A-Za-z0-9][A-Za-z0-9._:\/-]{0,127}$/.test(String(id || ""))
  }

  function bareClaudeModel(id) {
    return String(id || "").replace(/\[1m\]$/, "")
  }

  function validClaudeModelId(id) {
    return validModelId(bareClaudeModel(id))
  }

  function modelFamily(id) {
    if (id.indexOf("claude-opus") === 0) return "Anthropic · heavy"
    if (id.indexOf("claude-sonnet") === 0) return "Anthropic · balanced"
    if (id.indexOf("claude-haiku") === 0) return "Anthropic · fast"
    if (id.indexOf("claude-") === 0) return "Anthropic"
    if (id.indexOf("gpt-") === 0) return "OpenAI"
    if (id.indexOf("gemini-") === 0) return "Google"
    if (id.indexOf("grok-") === 0) return "xAI"
    return ""
  }

  readonly property var claudeModelOptions: modelOptions("claude", root.claudeModel)
  readonly property var claudeSmallModelOptions: modelOptions("claude", root.claudeSmallModel)
  readonly property var codexModelOptions: modelOptions("codex", root.codexModel)

  readonly property var codexEffortOptions: supportedEffortOptions(root.codexModel, [
    { value: "minimal", label: "minimal", description: "least deliberate" },
    { value: "low", label: "low", description: "fast" },
    { value: "medium", label: "medium", description: "balanced" },
    { value: "high", label: "high", description: "recommended" },
    { value: "xhigh", label: "xhigh", description: "more thorough" },
    { value: "max", label: "max", description: "very thorough" },
    { value: "ultra", label: "ultra", description: "slowest, most thorough" }
  ])

  // Claude Code's own --effort levels. "default" is not one of them: it means
  // leave the setting out entirely and let Claude Code decide, which is a
  // different state from pinning a level and the one a fresh install has.
  readonly property var claudeEffortOptions: supportedEffortOptions(bareClaudeModel(root.claudeModel), [
    { value: "default", label: "default", description: "let Claude Code choose" },
    { value: "low", label: "low", description: "fast" },
    { value: "medium", label: "medium", description: "balanced" },
    { value: "high", label: "high", description: "thorough" },
    { value: "xhigh", label: "xhigh", description: "more thorough" },
    { value: "max", label: "max", description: "slowest, most thorough" }
  ])

  function supportedEffortOptions(id, options) {
    var entry = root.models.find(function(model) { return model.id === id })
    if (!entry || !Array.isArray(entry.efforts)) return options
    var supported = options.filter(function(option) {
      return option.value === "default" || entry.efforts.indexOf(option.value) >= 0
    })
    return supported.length > 0 ? supported : options
  }

  function effortFor(options, preferred, fallback) {
    if (isOption(options, preferred)) return preferred
    return isOption(options, fallback) ? fallback : options[0].value
  }

  // Changing a model only means something once it is written to the client's
  // config, so a change to an already-wired client rewires it immediately.
  // Changing one that is off just records the choice for when it is turned on.
  //
  // Each setter validates before persisting: a rejected value is never stored,
  // so a bad id cannot be written once and then replayed out of settings.json
  // on every later start.
  function setClaudeModel(id) {
    if (id === root.claudeModel || !validClaudeModelId(id)) return
    persistSetting("claudeModel", id)
    if (root.claudeWired) useClaude()
  }

  function setClaudeSmallModel(id) {
    if (id === root.claudeSmallModel || !validClaudeModelId(id)) return
    persistSetting("claudeSmallModel", id)
    if (root.claudeWired) useClaude()
  }

  function setClaudeEffort(level) {
    if (level === root.claudeEffort || !isOption(root.claudeEffortOptions, level)) return
    persistSetting("claudeEffort", level)
    if (root.claudeWired) useClaude()
  }

  function setClaudeUltracode(enabled) {
    if (enabled === root.claudeUltracode) return
    persistSetting("claudeUltracode", enabled === true)
    if (root.claudeWired) useClaude()
  }

  function setCodexModel(id) {
    if (id === root.codexModel || !validModelId(id)) return
    persistSetting("codexModel", id)
    if (root.codexWired) useCodex()
  }

  function setCodexReasoningEffort(level) {
    if (level === root.codexReasoningEffort || !isOption(root.codexEffortOptions, level)) return
    persistSetting("codexReasoningEffort", level)
    if (root.codexWired) useCodex()
  }

  // Effort levels are a closed set the helper also enforces, so membership in
  // the list the panel offers is the whole check.
  function isOption(options, value) {
    for (var i = 0; i < options.length; i++) {
      if (options[i].value === value) return true
    }
    return false
  }

  // ------------------------------------------------------------- actions

  // Actions are fire-and-forget: each one changes state the next status poll
  // will observe, so the panel never needs their output. Serializing them
  // through one process keeps a double-click from racing two systemctl calls.
  Process {
    id: actionProcess
    running: false
    onExited: {
      if (root.pendingAction.length > 0) {
        var next = root.pendingAction
        root.pendingAction = []
        root.runAction(next)
      } else {
        // Deliberately after the action completes, not alongside it: the
        // point is to observe the world the action just made.
        root.refresh()
      }
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (text.trim() !== "") {
        root.lastError = text.trim().slice(0, 512)
      }
    }
  }

  property var pendingAction: []

  function runAction(argv) {
    if (actionProcess.running) {
      root.pendingAction = argv
      return
    }
    root.lastError = ""
    actionProcess.command = argv
    actionProcess.running = true
  }

  function helperArgs(action) {
    var argv = [root.helper, action, "--port", String(root.port), "--service", root.service]
    // Passed only when it passes the grammar. The helper validates it again
    // and refuses outright, so sending a malformed key would turn every
    // action into an error instead of just leaving the panel locked.
    if (root.apiKeyValid) argv = argv.concat(["--api-key", root.apiKey])
    return argv
  }

  function start() { if (canStartOrStop) runAction(helperArgs("start")) }
  function stop() { runAction(helperArgs("stop")) }
  function restart() { runAction(helperArgs("restart")) }
  function installUnit() { runAction(helperArgs("install-unit")) }
  function dashboard() { runAction(helperArgs("dashboard")) }

  // Wiring a client sends the stored model ids to the helper, which writes
  // them into a config file. The setters already validate, but a settings.json
  // edited by hand reaches these functions without passing one — so the values
  // are checked here too, where they actually leave QML. The helper rejects
  // them a second time; none of the three layers is load-bearing alone.
  function useClaude() {
    if (!validClaudeModelId(root.claudeModel) || !validClaudeModelId(root.claudeSmallModel)) {
      root.lastError = "Refusing to apply an invalid model id"
      return
    }
    var argv = helperArgs("use-claude")
      .concat(["--model", root.claudeModel, "--small-model", root.claudeSmallModel,
               "--effort", root.claudeEffort, root.claudeUltracode ? "--ultracode" : "--no-ultracode"])
    runAction(argv)
  }

  function useCodex() {
    if (!validModelId(root.codexModel)) {
      root.lastError = "Refusing to apply an invalid model id"
      return
    }
    runAction(helperArgs("use-codex")
      .concat(["--model", root.codexModel, "--reasoning-effort", root.codexReasoningEffort]))
  }

  function unsetClaude() { runAction(helperArgs("unset-claude")) }
  function unsetCodex() { runAction(helperArgs("unset-codex")) }

  // Sign-in cannot happen in the panel, and cannot happen through the service
  // either: the proxy authenticates before it binds a port, so a unit started
  // without a token crash-loops rather than hosting its own login. The flow is
  // a blocking device-code prompt, which needs a terminal — so the panel hands
  // off to one and lets the next status poll notice the token that appears.
  //
  function signInTerminal() {
    Quickshell.execDetached(["omarchy-launch-tui", root.helper, "auth"])
  }

  // ------------------------------------------------------------ formatting

  function formatCount(value) {
    var n = Number(value)
    if (!isFinite(n)) return "0"
    if (n >= 1000000) return (n / 1000000).toFixed(1).replace(/\.0$/, "") + "M"
    if (n >= 1000) return (n / 1000).toFixed(1).replace(/\.0$/, "") + "k"
    return String(Math.round(n))
  }

  function formatResetDate(value) {
    var text = String(value || "")
    if (text === "") return ""
    var parsed = new Date(text + "T00:00:00")
    if (isNaN(parsed.getTime())) return text
    return ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
            "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][parsed.getMonth()]
      + " " + parsed.getDate()
  }

  // "resets in 3d" reads better than a date you have to subtract from today,
  // but only while the window is short enough for that to mean anything.
  function formatResetCountdown() {
    var ms = root.resetMs
    if (!(ms > 0)) return root.resetDate === "" ? "" : "resets " + formatResetDate(root.resetDate)
    var minutes = Math.floor(ms / 60000)
    var hours = Math.floor(minutes / 60)
    var days = Math.floor(hours / 24)
    if (days > 0) return "resets in " + days + "d"
    if (hours > 0) return "resets in " + hours + "h"
    return "resets in " + Math.max(1, minutes) + "m"
  }

  // What the panel says under the title. Ordered by what blocks you next:
  // a missing binary before a missing token, a missing token before a stopped
  // service, since each one is a prerequisite for the next.
  //
  // There is no "signed out" rung below a running proxy. A proxy that could
  // not authenticate never reaches the point of listening, so "running" and
  // "signed in" are the same fact, reported once.
  readonly property string statusText: {
    if (!everLoaded) return "Checking"
    if (!proxyInstalled) return "copilot-proxy-api not installed"
    if (!hasToken && !reachable && commandAvailable && !unitInstalled) return "Not signed in"
    if (!unitInstalled) return "Service not installed"
    if (failed) return "Service failed"
    if (activating) return "Starting"
    if (!running) return "Stopped"
    if (!reachable) return "Starting"
    if (locked) return "Running · needs API key"
    return "Running"
  }
}

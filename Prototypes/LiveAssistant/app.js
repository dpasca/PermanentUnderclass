const $ = (selector) => document.querySelector(selector);

const eventNames = [
  "session.status",
  "transcript.partial",
  "transcript.final",
  "transcript.revised",
  "transcript.cleared",
  "reference.status",
  "usage.updated",
  "assistant.bridge",
  "assistant.draft",
  "assistant.working",
  "assistant.suggestion",
  "assistant.failed",
  "assistant.state",
  "stream.reset"
];

const mockScenarios = [
  {
    question: "“Tell me about a time you improved the performance of a critical system.”",
    candidateStart: "Yeah—the clearest one is probably our checkout path...",
    preamble: "The clearest example is our checkout path, where the slowdown was already affecting conversion.",
    beats: [
      { label: "What I tried", point: "I profiled it and found repeated inventory lookups." },
      { label: "Check", point: "I replayed real traffic and watched p95, not just averages." },
      { label: "Afterward", point: "I added a latency alert so the regression could not return quietly." }
    ],
    citation: "Projects/Checkout.md"
  },
  {
    question: "“What did you learn when that launch did not go to plan?”",
    candidateStart: "Honestly, that first rollout was messier than I expected...",
    preamble: "Honestly, that rollout was messier than I expected because I'd planned around the happy path.",
    beats: [
      { label: "First move", point: "I paused the rollout and added a compatibility layer." },
      { label: "Messy bit", point: "I got both teams debugging from the same timeline." },
      { label: "Now", point: "I now rehearse rollback and mixed-version cases before launch." }
    ],
    citation: "Projects/Rollout-retro.md"
  },
  {
    question: "“How do you decide when a low-latency system is ready to ship?”",
    candidateStart: "I start with what delay a person can actually feel...",
    preamble: "I start with the delay a person can actually feel, not an abstract latency target.",
    beats: [
      { label: "Break it down", point: "I measure capture, model, and display latency separately." },
      { label: "Try bad cases", point: "I replay awkward pauses and broken connections." },
      { label: "Good enough", point: "I ship when it feels fast without firing at the wrong time." }
    ],
    citation: "Projects/Audio-assistant.md"
  },
  {
    question: "“What tradeoff did you make to keep the assistant useful?”",
    candidateStart: "The awkward part was answering early without jumping in too soon...",
    preamble: "The awkward tradeoff was answering early without jumping in before the question was clear.",
    beats: [
      { label: "What I chose", point: "I started generation after a stable 800-millisecond pause." },
      { label: "Fallback", point: "I ran it again when the final turn arrived." },
      { label: "Still checking", point: "I still measured whether early cues were useful, not merely fast." }
    ],
    citation: "Architecture/Latency-harness.md"
  },
  {
    question: "“A CUDA kernel shows high occupancy but still runs slowly. What would you look at next?”",
    candidateStart: "I would not trust occupancy by itself; I would open Nsight Compute first...",
    preamble: "If occupancy is already high, I'd look past occupancy and open Nsight Compute.",
    beats: [
      { label: "Memory", point: "I would check coalescing, cache misses, and DRAM throughput." },
      { label: "Warp stalls", point: "I would use Nsight Compute to see why warps were stalled." },
      { label: "Then code", point: "I would inspect divergence, register spills, and expensive instructions." }
    ],
    citation: "Notes/CUDA-performance.md"
  },
  {
    question: "“Why might a tiled CUDA matrix multiply get slower when you increase the tile size?”",
    candidateStart: "My first guess is that the larger tile pushed resource use too far...",
    preamble: "My first guess is that the larger tile pushed resource use too far.",
    beats: [
      { label: "Residency", point: "I would check whether shared-memory use reduced residency." },
      { label: "Registers", point: "I would look for register pressure and local-memory spills." },
      { label: "I would test", point: "I would compare tile sizes and bank conflicts in Nsight." }
    ],
    citation: "Notes/CUDA-kernels.md"
  },
  {
    isWebSearchPreview: true,
    question: "“As of today, what is the latest stable CUDA Toolkit release, and what profiling change matters?”",
    candidateStart: "I would verify that against NVIDIA’s current release notes rather than trust memory...",
    preamble: "As of today, I'd verify both facts in NVIDIA's current release notes.",
    beats: [
      { label: "Current release", point: "I’d confirm the production release in NVIDIA’s current toolkit notes." },
      { label: "Profiler change", point: "I’d pull one documented profiling change from that same release." },
      { label: "Version check", point: "I’d separate toolkit, driver, and Nsight versions before answering." }
    ],
    citations: [
      {
        label: "NVIDIA CUDA Toolkit Release Notes",
        path: "https://docs.nvidia.com/cuda/cuda-toolkit-release-notes/index.html"
      }
    ],
    grounding: "webSearch",
    generationMilliseconds: 1_280,
    totalLatencyMilliseconds: 2_080
  }
];

const state = {
  mode: "connecting",
  connectionKind: "connecting",
  snapshot: null,
  stream: null,
  cursor: null,
  reconnectStartSequence: null,
  replayedDuringReconnect: 0,
  lastHeartbeatAt: 0,
  resyncing: false,
  currentCitationPath: "",
  currentSuggestion: null,
  visibleSuggestions: [],
  mockIndex: 0,
  mockGeneration: 0,
  mockHistory: [],
  renderedSuggestionID: null,
  latestReplyNumber: 0,
  replyPulse: null,
  fallbackTopicNumbers: new Map(),
  nextFallbackTopicNumber: 0,
  topicStartedAtByTopicID: new Map(),
  replyFocus: false,
  tryFirst: false,
  revealedTopic: null,
  assistanceCommandPending: false,
  mockElapsedSeconds: 24 * 60 + 18
};

let toastTimer;
let recoveryTimer;
let currentStageFitFrame;

function showToast(message) {
  const toast = $("#toast");
  toast.textContent = message;
  toast.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { toast.hidden = true; }, 1800);
}

function formatCurrency(value) {
  const places = value > 0 && value < 0.01 ? 4 : 2;
  return `$${Number(value || 0).toFixed(places)}`;
}

function formatDuration(seconds) {
  const minutes = Number(seconds || 0) / 60;
  return minutes < 1 ? `${Math.round(Number(seconds || 0))} sec` : `${minutes.toFixed(1)} min`;
}

function formatTime(dateValue) {
  const date = new Date(dateValue);
  if (Number.isNaN(date.getTime())) return "now";
  return new Intl.DateTimeFormat([], {
    hour: "numeric",
    minute: "2-digit",
    second: "2-digit"
  }).format(date);
}

function formatElapsedClock(totalSeconds) {
  const elapsed = Math.max(0, Math.floor(Number(totalSeconds) || 0));
  const hours = Math.floor(elapsed / 3600);
  const minutes = Math.floor((elapsed % 3600) / 60);
  const seconds = String(elapsed % 60).padStart(2, "0");
  if (hours > 0) {
    return `${hours}:${String(minutes).padStart(2, "0")}:${seconds}`;
  }
  return `${minutes}:${seconds}`;
}

function triggerLabel(trigger) {
  if (trigger === "partialTranscript") return "stable partial";
  if (trigger === "finalizedTurn") return "final turn";
  return "transcript moment";
}

function elapsedMilliseconds(startedAt, endedAt = Date.now()) {
  const start = new Date(startedAt).getTime();
  const end = typeof endedAt === "number" ? endedAt : new Date(endedAt).getTime();
  if (!Number.isFinite(start) || !Number.isFinite(end)) return null;
  return Math.max(0, Math.round(end - start));
}

function setConnectionStatus(kind, label, eyebrow = null) {
  state.connectionKind = kind;
  const chip = $("#connectionButton");
  chip.classList.remove("is-connected", "is-reconnecting", "is-disconnected");
  if (kind === "connected") chip.classList.add("is-connected");
  if (kind === "reconnecting") chip.classList.add("is-reconnecting");
  if (kind === "disconnected") chip.classList.add("is-disconnected");
  $("#connectionEyebrow").textContent = eyebrow || (kind === "connected" ? "CAUGHT UP" : "RECONNECTING");
  $("#connectionLabel").textContent = kind === "connected"
    ? "Connected"
    : kind === "reconnecting" ? "Reconnecting" : "Offline";
  chip.setAttribute("aria-label", label);
  chip.title = label;
  const popover = $("#connectionPopover");
  popover.classList.toggle("is-connected", kind === "connected");
  $("#popoverConnectionLabel").textContent = label;
  $("#conversationConnection").textContent = state.mode === "mock" ? "Synthetic preview"
    : kind === "connected" ? "Connected to Mac" : kind === "reconnecting" ? "Reconnecting…" : "Disconnected";
  renderInferenceStatus();
  if (state.snapshot) renderLanguageConversation();
}

function setInferenceStatus(kind, eyebrow, title, detail, checkCount = null) {
  const panel = $("#inferenceStatus");
  if (!panel) return;
  panel.className = `inference-status is-${kind}`;
  $("#inferenceEyebrow").textContent = eyebrow;
  $("#inferenceTitle").textContent = title;
  $("#inferenceDetail").textContent = detail;
  const count = $("#inferenceCount");
  count.hidden = checkCount === null;
  if (checkCount !== null) {
    count.textContent = `${checkCount.toLocaleString()} model call${checkCount === 1 ? "" : "s"}`;
  }
}

function renderInferenceStatus() {
  const snapshot = state.snapshot;
  const session = snapshot?.session;
  const assistant = snapshot?.assistant;
  const reference = snapshot?.reference;
  const checkCount = snapshot?.usage?.assistantModelCalls
    ?? snapshot?.usage?.assistantGenerations
    ?? 0;
  const hasLocalReferences = reference?.phase === "ready" && reference?.documentCount > 0;
  const meeting = session?.purpose === "meeting";
  const assistantName = meeting ? "Meeting Assistant" : "Answer Mirror";
  const otherSpeaker = meeting ? "other participant" : "interviewer";
  const plausibleRehearsal = session?.answerMode === "plausibleRehearsal";

  if (state.mode === "mock") {
    setInferenceStatus(
      "off",
      "PREVIEW ONLY · INFERENCE OFF",
      "No inference is happening",
      "These outlines are canned examples. Start the Mac app for live comparison."
    );
    return;
  }

  if (state.mode !== "live" || !snapshot) {
    setInferenceStatus(
      "connecting",
      "VERIFYING INFERENCE",
      "Checking the Mac host…",
      "Model outlines will not be labeled live until the host state is verified."
    );
    return;
  }

  if (state.connectionKind !== "connected") {
    setInferenceStatus(
      "delayed",
      "HOST STATUS DELAYED",
      "This display is reconnecting",
      "The Mac may keep analyzing, but this page cannot verify new inference until it catches up.",
      checkCount
    );
    return;
  }

  if (session?.isPreparingSyntheticInterview) {
    setInferenceStatus(
      "working",
      meeting ? "BUILDING GENERATED MEETING" : "BUILDING GENERATED INTERVIEW",
      `Generating five ${meeting ? "meeting" : "interview"} exchanges from the indexed references`,
      session.status || "The replay will begin as soon as the document-grounded scenario is ready.",
      checkCount
    );
    return;
  }

  if (!session?.isListening) {
    setInferenceStatus(
      "off",
      "CAPTURE STOPPED · INFERENCE OFF",
      "Capture is stopped",
      `Start a live ${meeting ? "meeting" : "interview"} or generated replay in the Mac app.`,
      checkCount
    );
    return;
  }

  if (session?.suggestionsPaused) {
    setInferenceStatus(
      "off",
      "INFERENCE PAUSED",
      "No inference is happening",
      `Transcript capture continues, but ${otherSpeaker} moments are not sent to ${assistantName}.`,
      checkCount
    );
    return;
  }

  if (assistant?.phase === "unavailable") {
    setInferenceStatus(
      "blocked",
      "INFERENCE UNAVAILABLE",
      "No inference is happening",
      assistant.lastError || "Assistant setup is incomplete on the Mac.",
      checkCount
    );
    return;
  }

  if (assistant?.phase === "failed") {
    setInferenceStatus(
      "failed",
      "INFERENCE FAILED",
      "The latest model check failed",
      assistant.lastError || "Transcript capture continues while the assistant needs attention.",
      checkCount
    );
    return;
  }

  if (session?.languageAssistanceMode && session.languageAssistanceMode !== "off") {
    const working = assistant?.phase === "working";
    setInferenceStatus(
      working ? "working" : "active",
      working ? "TRANSLATING" : "JAPANESE LANGUAGE ASSISTANCE",
      working ? "Translating the latest speech" : "Listening for the other speaker",
      "English translations update during speech or after completed local turns. Replies follow completed turns and include pronunciation and meaning.",
      checkCount
    );
    return;
  }

  if (replyTimedOut(assistant)) {
    setInferenceStatus("delayed", "REPLY TIMED OUT", "No new reply arrived in time",
      "The transcript is still live. Reply support will try again on the next question.", checkCount);
    return;
  }

  if (assistant?.draft?.text) {
    const firstText = Number.isFinite(
      assistant.draft.firstRenderableTextMilliseconds
    )
      ? ` after ${assistant.draft.firstRenderableTextMilliseconds.toLocaleString()} ms`
      : "";
    setInferenceStatus(
      "general",
      "LIVE TEXT DRAFT · VERIFY",
      `The answer is streaming now${firstText}`,
      "This plain-text experiment is displayed before structured grounding metadata is checked.",
      checkCount
    );
    return;
  }

  const pendingSpeech = unclassifiedInterviewerSpeech(assistant);
  if (pendingSpeech && !assistant?.bridge) {
    const drafting = assistant?.phase === "working";
    const holdingCue = Boolean(assistant?.suggestion);
    setInferenceStatus(
      drafting ? "working" : "general",
      holdingCue
        ? "LISTENING · CURRENT CUE HELD"
        : drafting ? "CHECKING INTERVIEWER SPEECH" : "LISTENING",
      holdingCue
        ? "Keeping the current answer visible"
        : drafting ? "Checking whether an answer is needed" : "Waiting for a stable interviewer pause",
      holdingCue
        ? "Unclassified interviewer speech cannot replace the cue until a model accepts a new bridge or answer."
        : "A model will decide whether this speech needs an answer before it takes over the display.",
      checkCount
    );
    return;
  }

  if (assistant?.bridge) {
    const bridgeTime = Number.isFinite(assistant.bridge.generationMilliseconds)
      ? ` in ${assistant.bridge.generationMilliseconds.toLocaleString()} ms`
      : "";
    setInferenceStatus(
      "general",
      "EARLY BRIDGE · EXPERIMENTAL",
      `A fact-free opening is ready${bridgeTime}`,
      assistant.phase === "working"
        ? "The full Answer Mirror cue is still being drafted and will replace it."
        : "This came from partial interviewer speech and may be replaced as the question becomes clearer.",
      checkCount
    );
    return;
  }

  if (assistant?.phase === "working") {
    const trigger = triggerLabel(assistant.evaluatingTrigger);
    const startDelay = elapsedMilliseconds(
      assistant.evaluationTriggeredAt,
      assistant.evaluationStartedAt
    );
    const timing = startDelay === null
      ? `Triggered by the latest ${trigger}.`
      : `Triggered by the latest ${trigger}; inference started after ${startDelay.toLocaleString()} ms.`;
    setInferenceStatus(
      plausibleRehearsal ? "general" : hasLocalReferences ? "working" : "general",
      plausibleRehearsal
        ? "PLAUSIBLE REHEARSAL · VERIFY"
        : hasLocalReferences ? "INFERENCE RUNNING NOW" : "INFERENCE RUNNING · GENERAL KNOWLEDGE",
      hasLocalReferences
        ? `Drafting ${meeting ? "grounded response" : "comparison"} beats from the latest ${trigger}`
        : `Drafting an honest response outline from the latest ${trigger}`,
      hasLocalReferences
        ? `${timing} Only ${otherSpeaker} speech triggers a new answer outline.`
        : `${timing} The result will be clearly labeled and should be verified.`,
      checkCount
    );
    return;
  }

  if (assistant?.phase === "ready" && assistant.suggestion) {
    const instantText = assistant.suggestion.deliveryMode === "instantText";
    const suggestionIsPlausible = assistant.suggestion.answerMode === "plausibleRehearsal"
      || plausibleRehearsal;
    const usesGeneralKnowledge = assistant.suggestion.grounding === "generalKnowledge"
      || !(assistant.suggestion.citations || []).length;
    const repairedGrounding = assistant.lastEvaluationOutcome === "repairedGrounding"
      || assistant.suggestion.inferenceOutcome === "repairedGrounding";
    const repairMilliseconds = assistant.suggestion.groundingRepairMilliseconds;
    const repairDetail = repairedGrounding
      ? ` Grounding was corrected with one retry${Number.isFinite(repairMilliseconds) ? `, adding ${repairMilliseconds.toLocaleString()} ms` : ""}.`
      : "";
    setInferenceStatus(
      instantText || suggestionIsPlausible || usesGeneralKnowledge ? "general" : "active",
      instantText
        ? "LIVE TEXT CUE · VERIFY"
        : suggestionIsPlausible
        ? "PLAUSIBLE REHEARSAL · VERIFY"
        : usesGeneralKnowledge
        ? "INFERENCE ACTIVE · GENERAL KNOWLEDGE"
        : "INFERENCE ACTIVE · LOCALLY GROUNDED",
      instantText
        ? "The streamed plain-text cue is complete"
        : suggestionIsPlausible
        ? "A project-specific rehearsal draft is ready"
        : usesGeneralKnowledge
        ? `${assistantName} outline ready without local support`
        : "A locally grounded answer outline is ready",
      instantText
        ? "It arrived without the structured grounding and citation contract; verify factual and personal claims before repeating it."
        : suggestionIsPlausible
        ? `Unsupported details are rehearsal assumptions, even when a citation anchors the real project.${repairDetail}`
        : usesGeneralKnowledge
        ? meeting
          ? `The outline marks what should be verified and avoids invented project facts.${repairDetail}`
          : `The outline is approach-oriented and avoids unverified personal claims.${repairDetail}`
        : `Based on event #${assistant.suggestion.basedOnSequence.toLocaleString()} · compare it with your transcript on the right.${repairDetail}`,
      checkCount
    );
    return;
  }

  if (["notAnswerable", "noSuggestion"].includes(assistant?.lastEvaluationOutcome)) {
    const checkedAt = assistant.lastEvaluationAt
      ? ` at ${formatTime(assistant.lastEvaluationAt)}`
      : "";
    const latency = Number.isFinite(assistant.lastEvaluationLatencyMilliseconds)
      ? ` in ${assistant.lastEvaluationLatencyMilliseconds.toLocaleString()} ms`
      : "";
    setInferenceStatus(
      hasLocalReferences ? "active" : "general",
      "INFERENCE ACTIVE · LATEST TURN CHECKED",
      `The model ran but did not find a clear ${meeting ? "meeting" : "interview"} question`,
      `Latest ${triggerLabel(assistant.lastEvaluationTrigger)} checked${latency}${checkedAt}. ${hasLocalReferences ? "Local material was available." : "General-knowledge fallback was available."}`,
      checkCount
    );
    return;
  }

  if (hasLocalReferences) {
    setInferenceStatus(
      "armed",
      "INFERENCE ARMED · LOCAL REFERENCES READY",
      `Waiting for the ${otherSpeaker}`,
      `A ${otherSpeaker} pause can produce grounded shorthand beats; your own speech stays in the transcript.`,
      checkCount
    );
  } else {
    setInferenceStatus(
      "general",
      "INFERENCE ARMED · GENERAL KNOWLEDGE",
      "No local supporting material",
      `${meeting ? "Meeting questions" : "Interviewer moments"} can still produce clearly labeled, cautious response outlines.`,
      checkCount
    );
  }
}

function showRecovery(title, detail, recovered = false) {
  const banner = $("#recoveryBanner");
  banner.hidden = false;
  banner.classList.toggle("is-recovered", recovered);
  $("#recoveryTitle").textContent = title;
  $("#recoveryDetail").textContent = detail;
  clearTimeout(recoveryTimer);
  if (recovered) recoveryTimer = setTimeout(() => { banner.hidden = true; }, 2300);
}

function updateWatermark(replayed = null) {
  const sequence = state.cursor?.sequence ?? 0;
  $("#popoverLastEvent").textContent = `#${sequence.toLocaleString()}`;
  const replayDetail = replayed === null
    ? `Event ${sequence.toLocaleString()} · live loopback`
    : `Event ${sequence.toLocaleString()} · ${replayed} event${replayed === 1 ? "" : "s"} replayed`;
  $("#resumeWatermark").innerHTML = `
    <svg viewBox="0 0 20 20" aria-hidden="true"><path d="M4 10l4 4 8-9"/></svg>
    <span><strong>Everything received</strong><small>${replayDetail}</small></span>
  `;
}

function renderSession(session) {
  if (!session) return;
  const synthetic = session.source === "syntheticInterview";
  const meeting = session.purpose === "meeting";
  const assistantAvailable = session.assistantAvailable !== false;
  $("#localTranscriptView").hidden = assistantAvailable;
  $("#currentStage").hidden = !assistantAvailable;
  $("#answerHistory").hidden = !assistantAvailable;
  if (!assistantAvailable) {
    $("#pausedState").hidden = true;
    $("#localTranscriptTitle").textContent = meeting
      ? "Meeting transcript"
      : "Interview transcript";
    $("#localTranscriptStatus").textContent = session.status
      || (session.isListening ? "Listening locally" : "Local capture is ready");
    $("#localLimitationsDetail").textContent = meeting
      ? "Text appears after each completed turn. Live partial words, Meeting Assistant cues, web search, and generated replays require an OpenAI API key."
      : "Text appears after each completed turn. Live partial words, Answer Mirror suggestions, web search, and generated replays require an OpenAI API key.";
  }
  $("#behaviorName").textContent = session.behaviorName
    || (meeting ? "Meeting assistant" : "Answer mirror");
  $("#behaviorDetail").textContent = session.behaviorDetail
    || (meeting
      ? "Ground concise response cues in the meeting references"
      : "Show 3–5 shorthand beats when the interviewer pauses");
  $("#assistantToggle").checked = !session.suggestionsPaused;
  $("#assistantState").textContent = session.isPreparingSyntheticInterview
    ? `Generating ${meeting ? "meeting" : "interview"} from references`
    : (session.suggestionsPaused
      ? "Transcript only"
      : (session.isListening
        ? `Waiting for ${meeting ? "meeting questions" : "interviewer pauses"}`
        : "Inference stops with capture"));
  $("#meetingTitle").textContent = session.title
    || (synthetic
      ? `Reference-grounded generated ${meeting ? "meeting" : "interview"}`
      : meeting ? "Live meeting" : "Live interview");
  if (state.mode === "live") {
    $("#modeRibbon").textContent = synthetic
      ? `GENERATED ${meeting ? "MEETING" : "INTERVIEW"} REPLAY · grounded in references · live response comparison`
      : meeting
        ? "LIVE MEETING · grounded Meeting Assistant · replayable SSE"
        : "LIVE INTERVIEW · host-owned assistant · replayable SSE";
  }
  const liveMeta = $(".transcript-meta span:first-child");
  const captureLabel = session.isPreparingSyntheticInterview
    ? "Preparing"
    : (session.isListening ? (synthetic ? "Generated replay" : "Live") : "Stopped");
  liveMeta.innerHTML = `<i></i> ${captureLabel}`;
  renderAssistant(state.snapshot?.assistant, session.suggestionsPaused);
  renderInferenceStatus();
}

function renderReference(reference) {
  if (!reference) return;
  $("#referenceFolderName").textContent = reference.folderName;
  const revision = reference.revision ? ` · rev ${reference.revision.slice(0, 8)}` : "";
  const warning = reference.issueCount ? ` · ${reference.issueCount} warning${reference.issueCount === 1 ? "" : "s"}` : "";
  $("#referenceFolderDetail").textContent = `${reference.documentCount} document${reference.documentCount === 1 ? "" : "s"}${revision}${warning}`;
  $("#referenceWatchTitle").textContent = reference.isWatching ? "Watched by this Mac" : "Host reference status";
  $("#referenceWatchDetail").textContent = reference.phase === "scanning"
    ? "Indexing local changes…"
    : reference.phase === "ready"
      ? "Changes are ingested automatically"
      : reference.configured
        ? "Local grounding unavailable · general fallback stays on"
        : "Optional · general fallback stays on";
  const readyIndicator = $(".source-ready");
  const isReady = reference.phase === "ready" && reference.documentCount > 0;
  readyIndicator.classList.toggle("is-ready", isReady);
  readyIndicator.classList.toggle("is-scanning", reference.phase === "scanning");
  readyIndicator.setAttribute(
    "aria-label",
    isReady ? "Ready" : reference.phase === "scanning" ? "Indexing" : "Not ready"
  );
  renderInferenceStatus();
}

function renderUsage(usage) {
  if (!usage) return;
  const total = formatCurrency(usage.estimatedTranscriptionCostUSD);
  $("#sessionCost").textContent = total;
  $("#costDialogTotal").textContent = total;
  $("#liveUsageDetail").textContent = `2 tracks · ${formatDuration(usage.liveAudioSeconds)}`;
  $("#liveUsageCost").textContent = formatCurrency(usage.estimatedLiveTranscriptionCostUSD);
  $("#finalUsageDetail").textContent = `GPT-Transcribe · ${formatDuration(usage.finalAudioSeconds)}`;
  $("#finalUsageCost").textContent = formatCurrency(usage.estimatedFinalTranscriptionCostUSD);
  const cache = usage.assistantCachedInputTokens
    ? ` · ${usage.assistantCachedInputTokens.toLocaleString()} cached`
    : "";
  const checks = usage.assistantGenerations ?? 0;
  const calls = usage.assistantModelCalls ?? checks;
  const repairAttempts = usage.assistantGroundingRepairAttempts ?? 0;
  const repairSuccesses = usage.assistantGroundingRepairSuccesses ?? 0;
  const repairMilliseconds = usage.assistantGroundingRepairMilliseconds ?? 0;
  const repair = repairAttempts
    ? repairAttempts === repairSuccesses
      ? ` · ${repairSuccesses.toLocaleString()} grounding repair${repairSuccesses === 1 ? "" : "s"} (+${repairMilliseconds.toLocaleString()} ms)`
      : ` · ${repairSuccesses.toLocaleString()}/${repairAttempts.toLocaleString()} grounding repairs succeeded (+${repairMilliseconds.toLocaleString()} ms)`
    : "";
  $("#assistantUsageDetail").textContent = `${checks.toLocaleString()} checks · ${calls.toLocaleString()} model calls${repair} · ${(usage.assistantInputTokens ?? 0).toLocaleString()} input / ${(usage.assistantOutputTokens ?? 0).toLocaleString()} output / ${(usage.assistantReasoningTokens ?? 0).toLocaleString()} reasoning tokens${cache}`;
  $("#assistantUsageCost").textContent = "tracked";
  renderInferenceStatus();
}

function createTurn(turn, partial = false) {
  const article = document.createElement("article");
  const isYou = turn.speaker === "you";
  article.className = `turn ${isYou ? "you" : "interviewer"}${partial ? " partial-turn" : ""}`;

  const header = document.createElement("header");
  const avatar = document.createElement("span");
  avatar.className = "speaker-avatar";
  const meeting = state.snapshot?.session?.purpose === "meeting";
  avatar.textContent = isYou ? "YOU" : meeting ? "OT" : "IV";
  const speaker = document.createElement("strong");
  speaker.textContent = isYou ? "You" : meeting ? "Other" : "Interviewer";
  const time = document.createElement("time");
  time.textContent = partial ? "now" : formatTime(turn.startedAt);
  header.append(avatar, speaker, time);

  const paragraph = document.createElement("p");
  paragraph.textContent = turn.text;
  if (partial) {
    const caret = document.createElement("span");
    caret.className = "partial-caret";
    paragraph.append(caret);
  }
  article.append(header, paragraph);
  return article;
}

function renderTranscriptInto(container, transcript) {
  if (!container) return;
  container.replaceChildren();
  const turns = transcript?.turns || [];
  const partials = transcript?.partials || [];
  if (!turns.length && !partials.length) {
    const empty = document.createElement("article");
    empty.className = "turn empty-transcript";
    const text = document.createElement("p");
    text.textContent = state.snapshot?.session?.purpose === "meeting"
      ? "Transcript turns will appear here when meeting capture starts."
      : "Transcript turns will appear here when a live interview or generated replay starts.";
    empty.append(text);
    container.append(empty);
    return;
  }
  if (turns.length) {
    const divider = document.createElement("div");
    divider.className = "time-divider";
    const label = document.createElement("span");
    label.textContent = formatTime(turns[0].startedAt).replace(/:\d{2}(?=\s|$)/, "");
    divider.append(label);
    container.append(divider);
  }
  turns.forEach((turn) => container.append(createTurn(turn)));
  partials.filter((partial) => partial.text).forEach((partial) => container.append(createTurn(partial, true)));
  requestAnimationFrame(() => { container.scrollTop = container.scrollHeight; });
}

function renderTranscript(transcript) {
  if (state.snapshot) return;
  renderTranscriptInto($("#transcriptScroll"), transcript);
  renderTranscriptInto($("#localTranscriptList"), transcript);
}

function answerHistoryFor(assistant) {
  const history = Array.isArray(assistant?.suggestionHistory)
    ? [...assistant.suggestionHistory]
    : [];
  const current = draftSuggestionFor(assistant?.draft) || assistant?.suggestion;
  if (current && !history.some((item) => item.id === current.id)) {
    history.unshift(current);
  }
  const unique = [];
  history.forEach((item) => {
    if (item && !unique.some((candidate) => candidate.id === item.id)) {
      unique.push(item);
    }
  });
  return unique.slice(0, 4);
}

function draftSuggestionFor(draft) {
  if (!draft?.text) return null;
  return {
    id: draft.id,
    replyNumber: draft.replyNumber,
    basedOnSequence: draft.basedOnSequence,
    topicID: draft.topicID,
    question: draft.question,
    preamble: draft.text,
    beats: [],
    citations: [],
    grounding: "generalKnowledge",
    confidence: "medium",
    generatedAt: draft.generatedAt,
    generationMilliseconds: draft.generationMilliseconds,
    firstRenderableTextMilliseconds: draft.firstRenderableTextMilliseconds,
    trigger: draft.trigger,
    answerMode: state.snapshot?.session?.answerMode ?? "grounded",
    deliveryMode: "instantText",
    isStreaming: true
  };
}

function topicIDFor(suggestion) {
  return suggestion?.topicID || suggestion?.id || "";
}

function unclassifiedInterviewerSpeech(assistant) {
  const transcript = state.snapshot?.transcript;
  const currentTopicID = topicIDFor(assistant?.draft || assistant?.suggestion);
  const partials = (transcript?.partials || []).filter((item) => (
    item?.speaker === "other" && item?.text
  ));
  const partial = partials[partials.length - 1];
  if (partial && (!currentTopicID || partial.id !== currentTopicID)) {
    return partial;
  }

  if (assistant?.phase !== "working") return null;
  const turns = (transcript?.turns || []).filter((item) => (
    item?.speaker === "other" && item?.text
  ));
  const turn = turns[turns.length - 1];
  return turn && (!currentTopicID || turn.id !== currentTopicID)
    ? turn
    : null;
}

function fallbackTopicNumber(suggestion, suggestions) {
  [...suggestions].reverse().forEach((item) => {
    const topicID = topicIDFor(item);
    if (!topicID || state.fallbackTopicNumbers.has(topicID)) return;
    state.nextFallbackTopicNumber += 1;
    state.fallbackTopicNumbers.set(topicID, state.nextFallbackTopicNumber);
  });
  const topicID = topicIDFor(suggestion);
  if (!state.fallbackTopicNumbers.has(topicID)) {
    state.nextFallbackTopicNumber += 1;
    state.fallbackTopicNumbers.set(topicID, state.nextFallbackTopicNumber);
  }
  return state.fallbackTopicNumbers.get(topicID);
}

function renderTopicContext(suggestion, suggestions) {
  const context = $("#topicContext");
  context.hidden = !suggestion;
  if (!suggestion) return;

  const suppliedTopicNumber = Number(suggestion.topicNumber);
  const topicNumber = Number.isInteger(suppliedTopicNumber) && suppliedTopicNumber > 0
    ? suppliedTopicNumber
    : fallbackTopicNumber(suggestion, suggestions);
  $("#topicNumber").textContent = topicNumber.toLocaleString();

  const topicID = topicIDFor(suggestion);
  if (!state.topicStartedAtByTopicID.has(topicID)) {
    const topicTimes = suggestions
      .filter((item) => topicIDFor(item) === topicID)
      .map((item) => new Date(item.generatedAt).getTime())
      .filter(Number.isFinite);
    state.topicStartedAtByTopicID.set(
      topicID,
      topicTimes.length ? Math.min(...topicTimes) : Date.now()
    );
  }
  updateTopicElapsedTime();
}

function updateTopicElapsedTime() {
  const suggestion = state.currentSuggestion;
  if (!suggestion) return;
  const startedAt = state.topicStartedAtByTopicID.get(topicIDFor(suggestion));
  if (!Number.isFinite(startedAt)) return;
  const elapsed = Math.max(0, Math.floor((Date.now() - startedAt) / 1000));
  const topicNumber = $("#topicNumber").textContent;
  $("#topicElapsed").textContent = formatElapsedClock(elapsed);
  $("#topicContext").setAttribute(
    "aria-label",
    `Topic ${topicNumber}, elapsed ${formatDuration(elapsed)}`
  );
}

function replaceAnswerBeats(container, beats, previousBeats = []) {
  container.replaceChildren();
  const currentBeats = beats || [];
  const previousByCurrentIndex = currentBeats.map(() => []);
  previousBeats.forEach((beat, index) => {
    if (!previousByCurrentIndex.length) return;
    const targetIndex = Math.min(index, previousByCurrentIndex.length - 1);
    previousByCurrentIndex[targetIndex].push(beat);
  });

  currentBeats.forEach((beat, index) => {
    const item = document.createElement("li");
    const label = document.createElement("strong");
    label.textContent = beat.label;
    const point = document.createElement("span");
    point.className = "answer-beat-current";
    point.textContent = beat.point;
    item.append(label, point);

    previousByCurrentIndex[index].forEach((previousBeat) => {
      const previous = document.createElement("div");
      previous.className = "answer-beat-earlier";
      const previousLabel = document.createElement("small");
      previousLabel.textContent = "EARLIER";
      const previousPoint = document.createElement("span");
      previousPoint.textContent = previousBeat.point;
      previous.append(previousLabel, previousPoint);
      item.append(previous);
    });
    container.append(item);
  });
}

function previousVersionFor(suggestions, current) {
  const currentTopicID = topicIDFor(current);
  return suggestions.find((suggestion) => (
    suggestion
      && suggestion.id !== current?.id
      && topicIDFor(suggestion) === currentTopicID
  )) || null;
}

function previousEntriesFor(suggestions, current) {
  const currentTopicID = topicIDFor(current);
  return suggestions
    .filter((suggestion) => (
      suggestion
        && suggestion.id !== current?.id
        && topicIDFor(suggestion) !== currentTopicID
    ))
    .slice(0, 3);
}

function outlineText(suggestion) {
  if (!suggestion) return "";
  if (suggestion.languageAssistance) {
    const { translation, reply } = suggestion.languageAssistance;
    return [suggestion.question, translation,
      reply?.segments.map((segment) => segment.text).join(""),
      reply?.kana, reply?.romaji, reply?.meaning].filter(Boolean).join("\n");
  }
  const assumptions = suggestion.answerMode === "plausibleRehearsal"
    && (suggestion.plausibleAssumptions || []).length
    ? `Verify: ${suggestion.plausibleAssumptions.join("; ")}`
    : null;
  return [
    suggestion.answerMode === "plausibleRehearsal"
      ? "[PLAUSIBLE REHEARSAL — VERIFY ASSUMPTIONS]"
      : null,
    suggestion.question,
    suggestion.preamble,
    ...(suggestion.beats || []).map((beat) => beat.point),
    assumptions
  ].filter(Boolean).join("\n");
}

function groundingText(suggestion) {
  if (suggestion.languageAssistance) return "AI translation · check important details";
  if (suggestion.deliveryMode === "instantText") {
    return "Live text draft · verify before repeating";
  }
  const citationCount = (suggestion.citations || []).length;
  const usesGeneralKnowledge = suggestion.grounding === "generalKnowledge" || citationCount === 0;
  const usesWebSearch = suggestion.grounding === "webSearch" && citationCount > 0;
  const meeting = state.snapshot?.session?.purpose === "meeting";
  if (suggestion.answerMode === "plausibleRehearsal") {
    return "Plausible rehearsal draft · verify assumptions";
  }
  if (usesGeneralKnowledge) {
    return meeting
      ? "Needs verification · no project facts invented"
      : "Approach-oriented · no personal claims added";
  }
  return usesWebSearch
    ? `Grounded in ${citationCount} public web source${citationCount === 1 ? "" : "s"}`
    : `Grounded in ${citationCount} Mac-hosted reference${citationCount === 1 ? "" : "s"}`;
}

function generationTimingText(suggestion) {
  const firstText = suggestion.firstRenderableTextMilliseconds;
  if (suggestion.deliveryMode === "instantText") {
    const firstTextPart = Number.isFinite(firstText)
      ? `first text ${firstText.toLocaleString()} ms`
      : "first text streamed";
    if (suggestion.isStreaming) {
      return `${firstTextPart} · streaming at ${Number(suggestion.generationMilliseconds || 0).toLocaleString()} ms`;
    }
    return `${firstTextPart} · complete ${Number(suggestion.generationMilliseconds || 0).toLocaleString()} ms`;
  }
  const assistantTime = Number(suggestion.generationMilliseconds || 0).toLocaleString();
  const totalTime = suggestion.totalLatencyMilliseconds;
  return Number.isFinite(totalTime)
    ? `assistant ${assistantTime} ms · transcript→cue ${totalTime.toLocaleString()} ms · ${triggerLabel(suggestion.trigger)}`
    : `assistant ${assistantTime} ms`;
}

function createWebCitationLinks(suggestion, className) {
  if (suggestion?.grounding !== "webSearch") return null;
  const citations = (suggestion.citations || []).filter((citation) => citation?.path);
  if (!citations.length) return null;
  const container = document.createElement("div");
  container.className = className;
  container.setAttribute("aria-label", "Public web sources");
  citations.forEach((citation, index) => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "web-citation-link";
    button.dataset.citationPath = citation.path;
    button.title = citation.path;
    button.textContent = `Source ${index + 1} · ${citation.label || citation.path} ↗`;
    container.append(button);
  });
  return container;
}

function createGoogleSearchSuggestions(suggestion, className) {
  const widgets = (suggestion?.googleSearchSuggestionsHTML || []).filter((html) => (
    typeof html === "string" && html.trim()
  ));
  if (!widgets.length) return null;

  const container = document.createElement("div");
  container.className = className;
  container.setAttribute("aria-label", "Google Search suggestions");
  widgets.forEach((html, index) => {
    const frame = document.createElement("iframe");
    frame.className = "google-search-suggestion-frame";
    frame.title = `Google Search suggestions ${index + 1}`;
    frame.setAttribute(
      "sandbox",
      "allow-same-origin allow-popups allow-popups-to-escape-sandbox"
    );
    frame.setAttribute("scrolling", "no");
    frame.srcdoc = html;
    frame.addEventListener("load", () => {
      const resize = () => {
        try {
          const documentElement = frame.contentDocument?.documentElement;
          const body = frame.contentDocument?.body;
          const height = Math.max(
            documentElement?.scrollHeight || 0,
            body?.scrollHeight || 0,
            40
          );
          frame.style.height = `${Math.min(height, 160)}px`;
        } catch {
          frame.style.height = "48px";
        }
      };
      resize();
      window.setTimeout(resize, 100);
    });
    container.append(frame);
  });
  return container;
}

function createLanguageAssistance(assistance) {
  if (!assistance) return null;
  const panel = document.createElement("section");
  panel.className = "language-assistance";
  const addLine = (label, text, className, language = "en") => {
    const row = document.createElement("div");
    row.className = className;
    const caption = document.createElement("small");
    caption.textContent = label;
    const content = document.createElement("p");
    content.lang = language;
    content.textContent = text;
    row.append(caption, content);
    panel.append(row);
    return content;
  };
  addLine("ENGLISH TRANSLATION", assistance.translation, "language-translation");
  if (assistance.reply) {
    const reply = assistance.reply;
    const sentence = addLine("SUGGESTED REPLY", "", "language-reply", "ja");
    reply.segments.forEach((segment) => {
      if (!segment.reading) {
        sentence.append(document.createTextNode(segment.text));
        return;
      }
      const ruby = document.createElement("ruby");
      const reading = document.createElement("rt");
      reading.textContent = segment.reading;
      ruby.append(document.createTextNode(segment.text), reading);
      sentence.append(ruby);
    });
    addLine("KANA", reply.kana, "language-reading", "ja");
    addLine("ROMAJI", reply.romaji, "language-reading", "ja-Latn");
    addLine("MEANING", reply.meaning, "language-meaning");
  }
  return panel;
}

function createHistoryRound(suggestion, index) {
  const round = document.createElement("article");
  round.className = "history-round";
  round.dataset.suggestionId = suggestion.id;

  const header = document.createElement("header");
  const eyebrow = document.createElement("small");
  const suppliedTopicNumber = Number(suggestion.topicNumber);
  const topicLabel = Number.isInteger(suppliedTopicNumber) && suppliedTopicNumber > 0
    ? ` · TOPIC ${suppliedTopicNumber.toLocaleString()}`
    : "";
  eyebrow.textContent = `${index === 0 ? "PREVIOUS TOPIC" : "EARLIER TOPIC"}${topicLabel}`;
  const question = document.createElement("strong");
  question.textContent = suggestion.question;
  header.append(eyebrow, question);

  const beats = document.createElement("ul");
  beats.className = "history-cues";
  (suggestion.beats || []).forEach((beat) => {
    const item = document.createElement("li");
    const point = document.createElement("span");
    point.textContent = beat.point;
    item.append(point);
    beats.append(item);
  });

  const preamble = document.createElement("p");
  preamble.className = "history-preamble";
  preamble.textContent = suggestion.preamble || "";
  preamble.hidden = !suggestion.preamble;

  beats.hidden = !beats.childElementCount;
  round.append(header, preamble, beats);
  const languageAssistance = createLanguageAssistance(suggestion.languageAssistance);
  if (languageAssistance) round.append(languageAssistance);
  const citations = createWebCitationLinks(
    suggestion,
    "history-web-citations"
  );
  if (citations) round.append(citations);
  const searchSuggestions = createGoogleSearchSuggestions(
    suggestion,
    "history-google-search-suggestions"
  );
  if (searchSuggestions) round.append(searchSuggestions);
  return round;
}

function scheduleCurrentStageFit() {
  cancelAnimationFrame(currentStageFitFrame);
  const stage = $("#currentStage");
  if (!stage.classList.contains("has-current")) {
    stage.style.removeProperty("--cue-scale");
    stage.dataset.fitScale = "1";
    return;
  }

  stage.style.setProperty("--cue-scale", "1");
  stage.dataset.fitScale = "1";
  let scale = 1;
  let attempts = 0;
  const fit = () => {
    const teleprompter = $(".teleprompter");
    const card = $("#earlyBridge").hidden
      ? $("#answerCard")
      : $("#earlyBridge");
    const teleprompterStyle = getComputedStyle(teleprompter);
    const availableHeight = teleprompter.clientHeight
      - (parseFloat(teleprompterStyle.paddingTop) || 0)
      - (parseFloat(teleprompterStyle.paddingBottom) || 0)
      - 8;
    const contentHeight = card.getBoundingClientRect().bottom
      - stage.getBoundingClientRect().top;
    if (!Number.isFinite(contentHeight) || contentHeight <= availableHeight) return;

    scale = Math.max(0.52, scale * availableHeight / contentHeight * 0.995);
    stage.style.setProperty("--cue-scale", scale.toFixed(3));
    stage.dataset.fitScale = scale.toFixed(3);
    attempts += 1;
    if (attempts < 4 && scale > 0.52) {
      currentStageFitFrame = requestAnimationFrame(fit);
    }
  };
  currentStageFitFrame = requestAnimationFrame(fit);
}

function renderEarlyBridge(bridge) {
  const panel = $("#earlyBridge");
  panel.hidden = !bridge;
  if (!bridge) return;
  $("#earlyBridgeText").textContent = bridge.text;
  $("#earlyBridgeTime").textContent = Number.isFinite(bridge.generationMilliseconds)
    ? `${bridge.generationMilliseconds.toLocaleString()} ms`
    : "";
}

function recallHeadingFor(suggestion) {
  if (suggestion?.deliveryMode === "instantText") return "RECALL · UNVERIFIED DRAFT";
  if (suggestion?.confidence === "low") return "RECALL · LOW CONFIDENCE";
  if (suggestion?.grounding === "localReferences" && suggestion.citations?.length) {
    return "RECALL · LOCAL REFERENCE";
  }
  return "RECALL · NO CITED REFERENCE";
}

function renderSuggestionStack(assistant) {
  const suggestions = answerHistoryFor(assistant);
  const current = draftSuggestionFor(assistant?.draft)
    || assistant?.suggestion
    || suggestions[0]
    || null;
  $("#currentStage").classList.toggle("has-current", Boolean(current));
  state.visibleSuggestions = suggestions;
  state.currentSuggestion = current;
  renderTopicContext(current, suggestions);
  $("#answerStack").hidden = !current;
  if (!current) {
    $("#answerHistory").hidden = true;
    $("#webCitations").hidden = true;
    $("#webCitations").replaceChildren();
    $("#googleSearchSuggestions").hidden = true;
    $("#googleSearchSuggestions").replaceChildren();
    scheduleCurrentStageFit();
    return null;
  }

  $("#replyLabel").textContent = current.replyNumber ? `REPLY #${current.replyNumber}` : "RESPONSE CUE";
  highlightReply($("#replyLabel"), current.replyNumber);
  const recall = current.answerMode === "recall";
  $("#answerCard").classList.toggle("is-recall", recall);
  $("#answerQuestion").textContent = current.question;
  const preamble = $("#answerPreamble");
  preamble.textContent = current.preamble || "";
  preamble.hidden = !current.preamble;
  const meeting = state.snapshot?.session?.purpose === "meeting";
  $("#answerLead").textContent = current.languageAssistance
    ? "Japanese language assistance" : meeting ? "Respond from here" : "Speak from here";
  $("#answerQuestion").previousElementSibling.textContent = current.languageAssistance
    ? "ORIGINAL SPEECH" : "QUESTION";
  const languageAssistance = createLanguageAssistance(current.languageAssistance);
  $("#languageAssistance").replaceChildren(...(languageAssistance ? [languageAssistance] : []));
  $("#languageAssistance").hidden = !languageAssistance;
  $("#answerBeats").hidden = Boolean(languageAssistance) || !current.beats?.length;
  // Corrections should replace the old facts in Recall. Keep other topics
  // available below the current cue without interleaving earlier answers.
  const previousVersion = recall ? null : previousVersionFor(suggestions, current);
  replaceAnswerBeats(
    $("#answerBeats"),
    current.beats,
    previousVersion?.beats || []
  );
  const webCitations = createWebCitationLinks(current, "web-citations");
  $("#webCitations").replaceChildren(...(webCitations?.children || []));
  $("#webCitations").hidden = !webCitations;
  const searchSuggestions = createGoogleSearchSuggestions(
    current,
    "google-search-suggestions"
  );
  $("#googleSearchSuggestions").replaceChildren(
    ...(searchSuggestions?.children || [])
  );
  $("#googleSearchSuggestions").hidden = !searchSuggestions;
  const citationCount = (current.citations || []).length;
  const usesGeneralKnowledge = current.grounding === "generalKnowledge" || citationCount === 0;
  const plausibleRehearsal = current.answerMode === "plausibleRehearsal";
  const instantText = current.deliveryMode === "instantText";
  $("#answerCard").classList.toggle("uses-general-knowledge", usesGeneralKnowledge);
  $("#answerCard").classList.toggle("is-plausible", plausibleRehearsal);
  $("#answerCard").classList.toggle("is-instant", instantText);
  $("#groundingNotice").hidden = Boolean(current.languageAssistance)
    || (!instantText && !plausibleRehearsal && !usesGeneralKnowledge);
  if (instantText && recall) {
    $("#groundingNotice strong").textContent = "CHECK BEFORE USING";
    $("#groundingNotice small").textContent = "This draft skips citation checks.";
  } else if (instantText) {
    $("#groundingNotice strong").textContent = "LIVE TEXT DRAFT · VERIFY";
    $("#groundingNotice small").textContent = current.isStreaming
      ? "Displayed before completion and before structured grounding checks."
      : "Completed without the structured grounding and citation contract.";
  } else if (plausibleRehearsal) {
    const assumptionCount = (current.plausibleAssumptions || []).length;
    $("#groundingNotice strong").textContent = "PLAUSIBLE REHEARSAL · VERIFY";
    $("#groundingNotice small").textContent = assumptionCount
      ? `${assumptionCount} invented premise${assumptionCount === 1 ? "" : "s"} disclosed; replace them with your real example.`
      : "Treat project details and causal claims as a template until verified.";
  } else if (usesGeneralKnowledge) {
    $("#groundingNotice strong").textContent = meeting
      ? "VERIFY BEFORE STATING"
      : "GENERAL GUIDANCE";
    $("#groundingNotice small").textContent = meeting
      ? "The references did not establish a factual answer."
      : "This cue is phrased as an approach, not as personal history.";
  }
  $("#groundingLabel").lastChild.textContent = ` ${groundingText(current)}`;
  $("#generationTime").textContent = generationTimingText(current);
  const citation = current.citations?.[0];
  state.currentCitationPath = citation?.path || "";
  $("#sourceCitationText").textContent = citation ? `${citation.label} · ${citation.path}` : "";
  $("#sourceCitation").hidden = !citation;
  $("#pinButton").classList.toggle("is-active", assistant?.pinnedSuggestionID === current.id);
  ["#pinButton", "#copyButton", "#dismissButton"].forEach((selector) => {
    $(selector).disabled = Boolean(current.isStreaming);
  });

  const previous = previousEntriesFor(suggestions, current);
  $("#answerHistory").hidden = previous.length === 0;
  $("#answerHistoryCount").textContent = `${previous.length} previous topic${previous.length === 1 ? "" : "s"}`;
  const historyCards = $("#answerHistoryCards");
  historyCards.replaceChildren(...previous.map(createHistoryRound));
  scheduleCurrentStageFit();

  if (state.renderedSuggestionID !== current.id) {
    state.renderedSuggestionID = current.id;
    $(".teleprompter").scrollTop = 0;
    if (recall || current.replyNumber || window.matchMedia("(prefers-reduced-motion: reduce)").matches) return current;
    $("#answerCard").animate(
      [{ opacity: 0.45, transform: "translateY(-5px)" }, { opacity: 1, transform: "translateY(0)" }],
      { duration: 260, easing: "ease-out" }
    );
  }
  return current;
}

// Completed model-aligned passages are stable. Only the draft at the end
// receives newer transcript text while its next translation is in flight.
function preservesCompletedLanguagePassages(previous, next) {
  if (!previous?.passages || !next?.passages) return false;
  for (const [index, passage] of previous.passages.entries()) {
    if (!passage.isComplete) break;
    const updated = next.passages[index];
    if (!updated?.isComplete || updated.source !== passage.source || updated.translation !== passage.translation) return false;
  }
  return true;
}

function languagePassagesForTurn(turn, result, stopped = false) {
  const language = result?.languageAssistance;
  const passages = (language?.passages || []).map((passage) => ({...passage}));
  if (!passages.length && language?.translation) {
    passages.push({source: result.question, translation: language.translation, isComplete: !turn.partial});
  }
  if (stopped && passages.length) return passages;
  let offset = 0;
  for (const passage of passages) {
    if (turn.text.startsWith(passage.source, offset)) {
      offset += passage.source.length;
      continue;
    }
    if (!passage.isComplete) {
      // ASR commonly revises the live tail. Keep that revision in the draft,
      // without duplicating all of the preceding Japanese above/below it.
      passage.source = turn.text.slice(offset);
      passage.pending = true;
    } else {
      // A completed translation still belongs to its original source until
      // the corrected translation arrives. Make the changed tail explicit.
      passages[0].correctedSource = turn.text;
    }
    return passages;
  }
  const pending = turn.text.slice(offset);
  if (pending) {
    const draft = passages.at(-1);
    if (draft && !draft.isComplete) {
      draft.source += pending;
      draft.pending = true;
    } else {
      passages.push({source: pending, translation: "", isComplete: false, pending: true});
    }
  }
  return passages;
}

// Only reader input pauses following. Layout changes, mode switches, and ASR
// corrections can move scrollTop upward without a person scrolling back.
function trackLanguageScroll(element, onScrollBack) {
  let previousTop = element.scrollTop;
  let touchY = 0;
  element.onwheel = (event) => { if (event.deltaY < 0) onScrollBack(); };
  element.onkeydown = (event) => {
    if (["ArrowUp", "PageUp", "Home"].includes(event.key)) onScrollBack();
  };
  element.ontouchstart = (event) => { touchY = event.touches[0].clientY; };
  element.ontouchmove = (event) => {
    const nextY = event.touches[0].clientY;
    if (nextY > touchY) onScrollBack();
    touchY = nextY;
  };
  element.onpointerdown = () => { element.dataset.pointerActive = "true"; };
  element.onscroll = () => {
    if (element.dataset.pointerActive === "true" && element.scrollTop < previousTop - 1) onScrollBack();
    previousTop = element.scrollTop;
  };
}

function followLanguageDraft(draftLog) {
  // Scroll each language independently. On narrow screens Japanese sits below
  // English; scrolling only the outer panel would hide the English subtitles.
  draftLog.querySelectorAll(".language-passage-pair > p").forEach((text) => {
    text.scrollTop = text.scrollHeight;
  });
  draftLog.scrollTop = draftLog.scrollHeight;
}

// Original speech is a projection of ASR state, independent of assistant output.
function originalPassagesForTurn(turn) {
  return turn.text ? [{source: turn.text, translation: "", isComplete: !turn.partial}] : [];
}

function highlightReply(badge, number) {
  if (!number || number <= state.latestReplyNumber || badge.hidden) return;
  state.latestReplyNumber = number;
  state.replyPulse?.cancel();
  if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
  const bright = { backgroundColor: "#ffe589", color: "#080a09", boxShadow: "0 0 0 4px #ffe58955, 0 0 18px #ffe58999" };
  const dim = { backgroundColor: "#183225", color: "#f6f4ed", boxShadow: "0 0 0 1px #6fe69b" };
  state.replyPulse = badge.animate([bright, bright, dim, bright, bright, dim], {
    duration: 1650, easing: "ease-in-out"
  });
}

function practiceAvailable(session) {
  return session?.purpose === "interview" && session.answerMode === "grounded"
    && session.replySuggestionsEnabled !== false
    && (!session.languageAssistanceMode || session.languageAssistanceMode === "off");
}

function replyTimedOut(assistant) {
  return assistant?.phase === "idle" && assistant.lastEvaluationOutcome === "timedOut";
}

function replyStatus(assistant, session) {
  if (!session.assistantAvailable) return "Add your selected assistant provider’s key in the Mac app to enable replies.";
  if (session.suggestionsPaused) return "Reply support paused";
  if (assistant?.lastError) return assistant.lastError;
  if (assistant?.phase === "working") return "Preparing a reply…";
  if (replyTimedOut(assistant)) return session.isListening
    ? "Reply timed out. The transcript is still live. Listening for the next question."
    : "The last reply timed out.";
  return "Suggestions appear when a reply is useful.";
}

function renderConversationReplies(panel, assistant, session) {
  const suggestions = answerHistoryFor(assistant).filter((item) => !item.languageAssistance);
  const practicing = state.tryFirst && practiceAvailable(session);
  const topic = topicIDFor(suggestions[0]);
  const concealed = practicing && topic && state.revealedTopic !== topic;
  const message = replyStatus(assistant, session);
  const key = JSON.stringify([suggestions, assistant?.bridge, assistant?.draft, message, practicing, concealed]);
  if (panel.dataset.suggestionId === key) return;
  panel.dataset.suggestionId = key;
  // Keep the number button mounted while streaming and finalization update the text.
  let heading = panel.querySelector(".reply-heading");
  if (!heading) {
    heading = document.createElement("h2");
    heading.className = "reply-heading";
    panel.replaceChildren(heading);
  }
  while (heading.nextSibling) heading.nextSibling.remove();
  const number = suggestions[0]?.replyNumber;
  if (number) {
    let jump = heading.querySelector("button");
    if (!jump) {
      heading.textContent = "Latest reply ";
      jump = document.createElement("button");
      jump.title = "Jump to latest reply";
      jump.onclick = () => { panel.scrollTop = 0; };
      heading.append(jump);
    }
    jump.textContent = `#${number}`;
    highlightReply(jump, number);
  } else {
    heading.textContent = "Reply support";
  }
  const status = document.createElement("p");
  status.textContent = message;
  panel.append(status);
  if (concealed) {
    if (assistant?.phase !== "working" && !replyTimedOut(assistant) && !assistant?.lastError) {
      status.textContent = "Try answering in your own words. A suggestion is ready.";
    }
    const reveal = document.createElement("button");
    reveal.className = "reveal-reply";
    reveal.textContent = "Show suggestion";
    reveal.onclick = () => {
      state.revealedTopic = topic;
      renderLanguageConversation();
    };
    panel.append(reveal);
    panel.scrollTop = 0;
    return;
  }
  if (assistant?.bridge) {
    const bridge = document.createElement("p");
    bridge.textContent = `EARLY BRIDGE · VERIFY · ${assistant.bridge.text}`;
    panel.append(bridge);
  }
  const visibleReplies = practicing ? suggestions.slice(0, 1) : suggestions;
  visibleReplies.forEach((suggestion, index) => {
    const round = createHistoryRound(suggestion, index);
    const label = index === 0 ? "CURRENT REPLY" : "EARLIER REPLY";
    round.querySelector("small").textContent = suggestion.replyNumber
      ? `${label} #${suggestion.replyNumber}` : label;
    const notice = document.createElement("p");
    notice.className = "reply-grounding";
    notice.textContent = suggestion.answerMode === "plausibleRehearsal"
      ? "PLAUSIBLE REHEARSAL · VERIFY" : suggestion.deliveryMode === "instantText"
        ? "LIVE TEXT DRAFT · VERIFY" : suggestion.grounding === "localReferences"
          ? "Grounded in your references" : "AI suggestion · check important details";
    round.prepend(notice);
    panel.append(round);
  });
}

function captureIndicator(session, mode, connectionKind) {
  if (mode === "mock") return "Synthetic preview";
  if (connectionKind !== "connected") return "Reconnecting…";
  if (session.isPreparingSyntheticInterview) return "Preparing replay";
  if (!session.isListening) return "Capture stopped";
  if (session.source === "syntheticInterview") return "Replay running";
  if (session.status?.startsWith("Microphone unavailable") || session.status === "Recovering microphone…") {
    return session.status;
  }
  return "Capture active";
}

function renderLanguageConversation() {
  const session = state.snapshot?.session;
  const assistant = state.snapshot?.assistant;
  const enabled = Boolean(session?.languageAssistanceMode && session.languageAssistanceMode !== "off");
  const visible = Boolean(session) && ((state.tryFirst && practiceAvailable(session)) || !(state.replyFocus && !enabled && session.replySuggestionsEnabled !== false));
  $("#meetingControls").hidden = !session;
  $("#languageConversation").hidden = !visible;
  $(".teleprompter").classList.toggle("is-language-mode", visible);
  if (!session) return false;
  $("#translationControl").checked = enabled;
  $("#repliesControl").checked = session.replySuggestionsEnabled ?? session.languageAssistanceMode !== "translation";
  $("#tryFirst").hidden = !practiceAvailable(session);
  $("#tryFirst").setAttribute("aria-pressed", String(state.tryFirst));
  $("#tryFirst").textContent = state.tryFirst ? "Try first · On" : "Try first";
  $("#replyFocusControl").hidden = enabled || !$("#repliesControl").checked || (state.tryFirst && practiceAvailable(session));
  $("#replyFocusControl").textContent = state.replyFocus ? "Show conversation" : "Focus on replies";
  $("#replyFocusControl").setAttribute("aria-pressed", String(state.replyFocus));
  $("#languageConversation").classList.toggle("original-only", !enabled);
  const indicator = captureIndicator(session, state.mode, state.connectionKind);
  $("#conversationConnection").textContent = session.isListening && session.assistantModel
    ? `${indicator} · ${session.assistantModel}` : indicator;
  if (!visible) return false;

  const replyPanel = $("#languageConversationReply");
  const showReplies = $("#repliesControl").checked;
  replyPanel.hidden = !showReplies;
  $(".language-conversation-columns").classList.toggle("translation-only", !showReplies);

  const status = $("#languageConversationStatus");
  const startHint = session.purpose === "meeting"
    ? "Start capture in the Mac app’s Meeting tab."
    : "Start capture in the Mac app’s Interview tab before beginning the mock interview.";
  status.textContent = session.isPreparingSyntheticInterview ? "Preparing replay…"
    : !session.isListening ? startHint
    : enabled && !session.assistantAvailable
    ? "Speech is still captured. Translation needs your selected assistant provider’s key and cloud access."
    : enabled && assistant?.lastError
      ? `Translation needs attention: ${assistant.lastError}`
      : session.suggestionsPaused ? "Assistance paused · speech and history remain visible"
      : session.liveTranscriptionAvailable === false
        ? "Text follows completed turns · live words need an OpenAI key when capture starts."
        : "Live subtitles follow the latest words · scroll back or pause to read earlier text";
  if (state.mode === "live" && state.connectionKind !== "connected") {
    status.textContent = "Reconnecting to the Mac · showing the last received conversation";
  }

  const history = enabled ? ((!session.isListening && assistant?.stoppedTranslationHistory)
    || assistant?.translationHistory
    || (assistant?.suggestionHistory || []).filter((item) => item.languageAssistance).slice().reverse()) : [];
  const translated = new Map(history.map((item) => [item.topicID || item.id, item]));
  const transcript = state.snapshot?.transcript;
  const turns = new Map((transcript?.turns || []).map((turn) => [turn.id, {...turn, partial: false}]));
  (transcript?.partials || []).filter((turn) => turn.text).forEach((turn) => {
    if (!turns.has(turn.id)) turns.set(turn.id, {...turn, partial: true});
  });
  // A translated partial may arrive between clearing the partial and final text.
  history.forEach((item) => {
    const id = item.topicID || item.id;
    if (!turns.has(id)) turns.set(id, {id, speaker: "other", text: item.question,
      partial: item.trigger === "partialTranscript", startedAt: item.generatedAt});
  });

  const log = $("#languageConversationLog");
  const draftLog = $("#languageLiveDraft");
  draftLog.setAttribute("aria-label", enabled ? "Live speech and provisional translation" : "Live speech");
  const followButton = $("#languageFollowLive");
  const updateFollowButton = () => {
    const following = log.dataset.follow !== "false";
    followButton.textContent = following ? "Pause scrolling" : "Follow live";
    followButton.setAttribute("aria-pressed", String(following));
    followButton.title = following ? "Keep your reading position while new passages arrive" : "Jump to the latest passage and follow new speech";
  };
  // The button label can reflow the header on narrow windows. Set it before
  // measuring or scrolling the reading area below it.
  updateFollowButton();
  draftLog.hidden = !session.isListening;
  for (const container of [log, draftLog]) {
    [...container.children].filter((row) => !row.dataset.passageId).forEach((row) => row.remove());
  }
  const follow = log.dataset.follow !== "false";
  const scrollTop = log.scrollTop;
  const logTop = log.getBoundingClientRect().top;
  const anchor = [...log.children].find((row) => row.getBoundingClientRect().bottom > logTop);
  const anchorOffset = anchor ? anchor.getBoundingClientRect().top - logTop : 0;
  const oldRows = new Map([...log.children, ...draftLog.children].map((row) => [row.dataset.passageId, row]));
  const retained = new Set();
  const historyRows = [], draftRows = [];
  let addedHistory = false;
  for (const turn of turns.values()) {
    const result = translated.get(turn.id);
    const passages = enabled && turn.speaker !== "you"
      ? languagePassagesForTurn(turn, result, !session.isListening)
      : originalPassagesForTurn(turn);
    for (const [index, passage] of passages.entries()) {
      const id = `${turn.id}:${index}`;
      let row = oldRows.get(id);
      if (!row) {
        row = document.createElement("article");
        row.dataset.turnId = turn.id;
        row.dataset.passageId = id;
        row.dataset.order = log.dataset.nextOrder || "0";
        log.dataset.nextOrder = String(Number(row.dataset.order) + 1);
        const label = document.createElement("small");
        const pair = document.createElement("div"); pair.className = "language-passage-pair";
        const translation = document.createElement("p"); translation.className = "language-translated"; translation.lang = "en";
        const source = document.createElement("p"); source.className = "language-source";
        pair.append(translation, source);
        row.append(label, pair);
      }
      const [label, pair] = row.children;
      const [translation, source] = pair.children;
      const ownSpeech = turn.speaker === "you";
      row.classList.toggle("is-draft", !passage.isComplete);
      row.classList.toggle("is-own-speech", ownSpeech);
      const phase = !enabled || ownSpeech ? (turn.partial ? "LIVE · may change" : "TRANSCRIPT") : passage.wasRevised ? "TRANSCRIPT CORRECTED"
        : passage.isComplete ? "ENGLISH" : passage.pending ? "LIVE · translating" : "LIVE DRAFT · may change";
      const labelText = `${ownSpeech ? "You" : "Other speaker"} · ${phase}`;
      if (label.textContent !== labelText) label.textContent = labelText;
      if (source.textContent !== passage.source) source.textContent = passage.source;
      const meaning = passage.translation || (ownSpeech || !enabled ? "" : "Translating…");
      if (translation.textContent !== meaning) translation.textContent = meaning;
      const isLiveDraft = session.isListening && (ownSpeech || !enabled ? turn.partial : !passage.isComplete && (turn.partial || Boolean(result)));
      for (const text of [translation, source]) {
        if (isLiveDraft) text.tabIndex = 0;
        else {
          text.removeAttribute("tabindex");
          text.onscroll = null;
        }
      }
      if (!isLiveDraft && row.parentElement !== log) addedHistory = true;
      (isLiveDraft ? draftRows : historyRows).push(row);
      // Final refinements never become a giant replacement conversation row.
      const correction = index === 0 && result && result.question !== turn.text
        && (!session.isListening || passage.correctedSource) ? turn.text : "";
      let details = row.querySelector("details");
      if (correction) {
        if (!details) {
          details = document.createElement("details"); details.className = "language-source-correction";
          const summary = document.createElement("summary"); summary.textContent = "Final transcript · may contain corrections to the live passages";
          details.append(summary, document.createElement("p")); row.append(details);
        }
        if (details.lastElementChild.textContent !== correction) details.lastElementChild.textContent = correction;
      } else if (details) details.remove();
      retained.add(id);
    }
  }
  oldRows.forEach((row, id) => { if (!retained.has(id)) row.remove(); });
  for (const [container, rows] of [[log, historyRows], [draftLog, draftRows]]) {
    rows.sort((a, b) => Number(a.dataset.order) - Number(b.dataset.order));
    rows.forEach((row, index) => {
      if (container.children[index] !== row) container.insertBefore(row, container.children[index] || null);
    });
  }
  draftLog.classList.toggle("is-empty", !draftRows.length);
  draftLog.classList.toggle("has-multiple-speakers", draftRows.length > 1);
  $(".language-conversation-reader").classList.toggle("has-no-history", !historyRows.length);
  if (!draftRows.length && session.isListening) {
    const hint = document.createElement("p");
    hint.textContent = "Listening for speech… Completed speech stays in the history below.";
    draftLog.replaceChildren(hint);
  }
  if (!turns.size) {
    const empty = document.createElement("p");
    empty.textContent = session.isListening || session.isPreparingSyntheticInterview
      ? "Both sides of the conversation will appear here as speech is transcribed."
      : "Live Display is a viewer. Opening it does not start audio capture.";
    log.replaceChildren(empty);
  }
  if (follow && addedHistory) log.scrollTop = log.scrollHeight;
  else if (anchor?.isConnected) log.scrollTop += anchor.getBoundingClientRect().top - logTop - anchorOffset;
  else log.scrollTop = scrollTop;
  if (follow) followLanguageDraft(draftLog);
  const pauseFollowing = () => {
    log.dataset.follow = "false";
    updateFollowButton();
  };
  for (const scroller of [log, draftLog, ...draftLog.querySelectorAll(".language-passage-pair > p")]) {
    trackLanguageScroll(scroller, pauseFollowing);
  }
  followButton.onclick = () => {
    log.dataset.follow = String(log.dataset.follow === "false");
    updateFollowButton();
    if (log.dataset.follow === "true") log.scrollTop = log.scrollHeight;
    renderLanguageConversation();
  };

  if (!enabled) {
    renderConversationReplies(replyPanel, assistant, session);
    return true;
  }
  const reply = [...history].reverse().find((item) => item.languageAssistance?.reply);
  const replyID = `japanese:${reply?.id || "none"}`;
  if (replyPanel.dataset.suggestionId !== replyID) {
    replyPanel.dataset.suggestionId = replyID;
    const heading = document.createElement("h2"); heading.textContent = "Suggested reply";
    const context = document.createElement("p");
    context.textContent = reply ? `Reply to: ${reply.question}` : "A Japanese reply with pronunciation will appear after the other speaker finishes a turn.";
    replyPanel.replaceChildren(heading, context);
    if (reply) {
      const content = createLanguageAssistance(reply.languageAssistance);
      content.firstElementChild.remove(); // The translation is already beside its original speech.
      replyPanel.append(content);
    }
  }
  return true;
}

function renderAssistant(assistant, paused = state.snapshot?.session?.suggestionsPaused) {
  if (renderLanguageConversation()) {
    $("#currentStage").hidden = true;
    $("#localTranscriptView").hidden = true;
    $("#answerHistory").hidden = true;
    $("#pausedState").hidden = true;
    return;
  }
  if (state.snapshot?.session?.assistantAvailable === false) {
    $("#currentStage").hidden = true;
    $("#answerHistory").hidden = true;
    $("#pausedState").hidden = true;
    return;
  }
  $("#currentStage").hidden = false;
  renderInferenceStatus();
  const empty = $("#pausedState");
  const listeningStrip = $("#listeningStrip");
  const meeting = state.snapshot?.session?.purpose === "meeting";
  const bridge = assistant?.bridge || null;
  const pendingSpeech = bridge ? null : unclassifiedInterviewerSpeech(assistant);
  const suggestion = renderSuggestionStack(
    bridge
      ? { ...assistant, suggestion: null, suggestionHistory: [] }
      : assistant
  );
  renderEarlyBridge(bridge);
  const plausibleRehearsal = suggestion?.answerMode === "plausibleRehearsal"
    || state.snapshot?.session?.answerMode === "plausibleRehearsal";
  const recall = suggestion?.answerMode === "recall"
    || state.snapshot?.session?.answerMode === "recall";
  listeningStrip.hidden = !suggestion;
  listeningStrip.classList.remove("is-updating", "is-plausible");
  listeningStrip.classList.toggle("is-plausible", plausibleRehearsal);
  $("#confidenceLabel").hidden = false;
  $("#topicEyebrow").textContent = plausibleRehearsal
    ? "PLAUSIBLE REHEARSAL · VERIFY"
    : recall ? recallHeadingFor(suggestion) : "CURRENT TOPIC";
  if (suggestion) {
    $("#questionText").textContent = suggestion.question;
    $("#confidenceLabel").innerHTML = suggestion.deliveryMode === "instantText"
      ? `<i></i> ${suggestion.isStreaming ? "streaming · verify" : "plain text · verify"}`
      : `<i></i> ${suggestion.confidence} confidence`;
  }

  if (bridge) {
    $("#currentStage").classList.add("has-current");
    $("#answerStack").hidden = true;
    $("#answerHistory").hidden = true;
    listeningStrip.hidden = false;
    listeningStrip.classList.add("is-updating", "is-plausible");
    $("#confidenceLabel").hidden = true;
    $("#topicEyebrow").textContent = "EARLY BRIDGE · PARTIAL QUESTION";
    $("#questionText").textContent = bridge.sourceText;
    $("#topicContext").hidden = true;
    empty.hidden = true;
    $("#assistantState").textContent = assistant?.phase === "working"
      ? "Early bridge ready; drafting the full cue"
      : "Early bridge ready from partial speech";
    scheduleCurrentStageFit();
    return;
  }

  if (pendingSpeech) {
    if (suggestion) {
      listeningStrip.hidden = false;
      listeningStrip.classList.add("is-updating");
      $("#confidenceLabel").hidden = true;
      $("#topicEyebrow").textContent = plausibleRehearsal
        ? "PLAUSIBLE CUE HELD · VERIFY"
        : "CURRENT CUE HELD · CHECKING SPEECH";
      $("#questionText").textContent = suggestion.question;
      empty.hidden = true;
      $("#assistantState").textContent = "Keeping the current cue visible while checking interviewer speech";
      scheduleCurrentStageFit();
      return;
    }

    $("#currentStage").classList.add("has-current");
    $("#answerStack").hidden = true;
    $("#answerHistory").hidden = true;
    listeningStrip.hidden = false;
    listeningStrip.classList.add("is-updating");
    $("#confidenceLabel").hidden = true;
    $("#topicEyebrow").textContent = "CHECKING INTERVIEWER SPEECH";
    $("#questionText").textContent = "Waiting to see whether a new answer is needed…";
    $("#topicContext").hidden = true;
    empty.hidden = true;
    $("#assistantState").textContent = "Checking interviewer speech before showing a cue";
    scheduleCurrentStageFit();
    return;
  }

  if (paused) {
    empty.hidden = Boolean(suggestion);
    if (!suggestion) {
      $("#emptyStateSymbol").textContent = "Ⅱ";
      $("#emptyStateTitle").textContent = "Live response outlines paused";
      $("#emptyStateDetail").textContent = "The transcript is still arriving. Resume when you want response cues again.";
    }
    return;
  }

  if (assistant?.phase === "working") {
    listeningStrip.hidden = false;
    listeningStrip.classList.add("is-updating");
    if (suggestion?.isStreaming) {
      $("#topicEyebrow").textContent = recall ? recallHeadingFor(suggestion) : "LIVE TEXT DRAFT · VERIFY";
      $("#questionText").textContent = suggestion.question;
      empty.hidden = true;
      $("#assistantState").textContent = "Streaming a plain-text answer cue";
      scheduleCurrentStageFit();
      return;
    }
    if (suggestion) {
      $("#topicEyebrow").textContent = plausibleRehearsal
        ? "PLAUSIBLE REHEARSAL · NEXT DRAFT"
        : "CURRENT TOPIC · NEXT CUE DRAFTING";
    } else {
      $("#topicEyebrow").textContent = plausibleRehearsal
        ? "PLAUSIBLE REHEARSAL · DRAFTING"
        : "NEXT TOPIC";
      $("#questionText").textContent = recall
        ? "Checking the question…"
        : `Drafting shorthand beats from the latest ${triggerLabel(assistant.evaluatingTrigger)}…`;
    }
    empty.hidden = true;
    $("#assistantState").textContent = "Drafting an answer outline";
    return;
  }

  if (assistant?.phase === "failed" || assistant?.phase === "unavailable") {
    empty.hidden = Boolean(suggestion);
    if (!suggestion) {
      $("#emptyStateSymbol").textContent = "!";
      $("#emptyStateTitle").textContent = assistant.phase === "unavailable" ? "Assistant setup needed" : "Assistant needs attention";
      $("#emptyStateDetail").textContent = assistant.lastError || "The transcript continues while the assistant recovers.";
    }
    return;
  }

  if (!suggestion) {
    empty.hidden = false;
    const session = state.snapshot?.session;
    const reference = state.snapshot?.reference;
    const checkedWithoutGuidance = ["notAnswerable", "noSuggestion"].includes(
      assistant?.lastEvaluationOutcome
    );
    if (session?.isPreparingSyntheticInterview) {
      $("#emptyStateSymbol").textContent = "AI";
      $("#emptyStateTitle").textContent = `Building the generated ${meeting ? "meeting" : "interview"}`;
      $("#emptyStateDetail").textContent = `The first ${meeting ? "meeting" : "interviewer"} question will appear when the five document-grounded exchanges are ready.`;
    } else if (session?.isListening && replyTimedOut(assistant)) {
      $("#emptyStateSymbol").textContent = "!";
      $("#emptyStateTitle").textContent = "Reply timed out";
      $("#emptyStateDetail").textContent = "Listening for the next question.";
    } else if (!session?.isListening) {
      $("#emptyStateSymbol").textContent = "■";
      $("#emptyStateTitle").textContent = `${meeting ? "Meeting" : "Interview"} capture is stopped`;
      $("#emptyStateDetail").textContent = `Start a live ${meeting ? "meeting" : "interview"} or generated replay in the Mac app.`;
    } else {
      const hasLocalReferences = reference?.phase === "ready" && reference?.documentCount > 0;
      $("#emptyStateSymbol").textContent = checkedWithoutGuidance ? "✓" : "AI";
      $("#emptyStateTitle").textContent = checkedWithoutGuidance
        ? `${meeting ? "Meeting" : "Interviewer"} moment checked`
        : `Waiting for the ${meeting ? "other participant" : "interviewer"}`;
      $("#emptyStateDetail").textContent = checkedWithoutGuidance
        ? "The model ran but did not have a sufficiently clear question to outline."
        : hasLocalReferences
          ? `A ${meeting ? "participant" : "interviewer"} pause can start a grounded answer outline before turn finalization.`
          : `${meeting ? "Meeting questions" : "Interviewer pauses"} can produce clearly labeled, cautious response outlines.`;
    }
    return;
  }

  empty.hidden = true;
  if (assistant?.phase === "ready") {
    listeningStrip.hidden = false;
  }
}

function renderSnapshot(snapshot) {
  if (state.snapshot?.streamId !== snapshot.streamId) {
    state.renderedSuggestionID = null;
    state.latestReplyNumber = 0;
    state.fallbackTopicNumbers.clear();
    state.nextFallbackTopicNumber = 0;
    state.topicStartedAtByTopicID.clear();
  }
  state.snapshot = snapshot;
  state.cursor = { streamId: snapshot.streamId, sequence: snapshot.watermark };
  renderSession(snapshot.session);
  renderReference(snapshot.reference);
  renderUsage(snapshot.usage);
  renderTranscript(snapshot.transcript);
  renderAssistant(snapshot.assistant, snapshot.session.suggestionsPaused);
  updateWatermark();
}

function upsertByID(items, value) {
  const index = items.findIndex((item) => item.id === value.id);
  if (index === -1) items.push(value);
  else items[index] = value;
}

function applyEnvelope(envelope) {
  state.lastHeartbeatAt = Date.now();
  if (!state.snapshot || envelope.streamId !== state.snapshot.streamId) {
    void resyncSnapshot("producer changed");
    return;
  }
  if (envelope.name === "stream.reset") {
    void resyncSnapshot(envelope.payload?.reason || "stream reset");
    return;
  }
  if (envelope.sequence <= state.cursor.sequence) return;
  if (envelope.sequence !== state.cursor.sequence + 1) {
    void resyncSnapshot("event gap detected");
    return;
  }

  const payload = envelope.payload;
  switch (envelope.name) {
    case "session.status":
      if (state.snapshot.session?.isListening && !payload.isListening) {
        state.snapshot.assistant.stoppedTranslationHistory = [...(state.snapshot.assistant.translationHistory || [])];
      } else if (payload.isListening && !state.snapshot.session?.isListening) {
        state.snapshot.assistant.stoppedTranslationHistory = null;
      }
      state.snapshot.session = payload;
      renderSession(payload);
      break;
    case "transcript.partial":
      state.snapshot.transcript.partials = state.snapshot.transcript.partials.filter((item) => item.id !== payload.id);
      if (payload.text) state.snapshot.transcript.partials.push(payload);
      renderTranscript(state.snapshot.transcript);
      renderAssistant(state.snapshot.assistant);
      break;
    case "transcript.final":
    case "transcript.revised":
      upsertByID(state.snapshot.transcript.turns, payload);
      state.snapshot.transcript.turns.sort((a, b) => new Date(a.startedAt) - new Date(b.startedAt) || a.id.localeCompare(b.id));
      state.snapshot.transcript.partials = state.snapshot.transcript.partials.filter((item) => item.id !== payload.id);
      renderTranscript(state.snapshot.transcript);
      renderAssistant(state.snapshot.assistant);
      break;
    case "transcript.cleared":
      state.latestReplyNumber = 0;
      state.snapshot.assistant.suggestionHistory = [];
      state.snapshot.assistant.suggestion = null;
      state.snapshot.assistant.draft = null;
      state.snapshot.transcript = payload;
      state.snapshot.assistant.translationHistory = [];
      state.snapshot.assistant.stoppedTranslationHistory = null;
      $("#languageConversationLog").dataset.nextOrder = "0";
      renderTranscript(payload);
      renderAssistant(state.snapshot.assistant);
      break;
    case "reference.status":
      state.snapshot.reference = payload;
      renderReference(payload);
      break;
    case "usage.updated":
      state.snapshot.usage = payload;
      renderUsage(payload);
      break;
    case "assistant.working":
      state.snapshot.assistant.phase = "working";
      state.snapshot.assistant.draft = null;
      state.snapshot.assistant.lastError = null;
      state.snapshot.assistant.evaluatingSequence = payload.basedOnSequence;
      state.snapshot.assistant.evaluatingTrigger = payload.trigger;
      state.snapshot.assistant.evaluationTriggeredAt = payload.triggeredAt;
      state.snapshot.assistant.evaluationStartedAt = payload.startedAt;
      renderAssistant(state.snapshot.assistant);
      break;
    case "assistant.bridge":
      state.snapshot.assistant.bridge = payload;
      renderAssistant(state.snapshot.assistant);
      break;
    case "assistant.draft":
      state.snapshot.assistant.phase = "working";
      state.snapshot.assistant.bridge = null;
      state.snapshot.assistant.draft = payload;
      renderAssistant(state.snapshot.assistant);
      break;
    case "assistant.suggestion":
      state.snapshot.assistant.phase = "ready";
      state.snapshot.assistant.bridge = null;
      state.snapshot.assistant.draft = null;
      state.snapshot.assistant.suggestion = payload;
      if (payload.languageAssistance) {
        const history = state.snapshot.assistant.translationHistory ||= [];
        const topicID = payload.topicID || payload.id;
        const index = history.findIndex((item) => (item.topicID || item.id) === topicID);
        if (index < 0) history.push(payload);
        else history[index] = payload;
        if (!state.snapshot.session.isListening) {
          const stopped = state.snapshot.assistant.stoppedTranslationHistory ||= [];
          const stoppedIndex = stopped.findIndex((item) => (item.topicID || item.id) === topicID);
          if (stoppedIndex < 0) stopped.push(payload);
          else if (preservesCompletedLanguagePassages(stopped[stoppedIndex].languageAssistance, payload.languageAssistance)) stopped[stoppedIndex] = payload;
        }
      }
      state.snapshot.assistant.suggestionHistory = [
        payload,
        ...(state.snapshot.assistant.suggestionHistory || []).filter((item) => item.id !== payload.id)
      ].slice(0, 4);
      state.snapshot.assistant.lastError = null;
      state.snapshot.assistant.evaluatingSequence = null;
      state.snapshot.assistant.lastEvaluatedSequence = payload.basedOnSequence;
      state.snapshot.assistant.lastEvaluationAt = payload.generatedAt;
      state.snapshot.assistant.lastEvaluationOutcome = payload.inferenceOutcome || "suggestion";
      state.snapshot.assistant.lastEvaluationTrigger = payload.trigger;
      state.snapshot.assistant.lastEvaluationLatencyMilliseconds = payload.totalLatencyMilliseconds;
      state.snapshot.assistant.evaluatingTrigger = null;
      state.snapshot.assistant.evaluationTriggeredAt = null;
      state.snapshot.assistant.evaluationStartedAt = null;
      renderAssistant(state.snapshot.assistant);
      break;
    case "assistant.failed":
      state.snapshot.assistant.phase = payload.phase || "failed";
      state.snapshot.assistant.bridge = null;
      state.snapshot.assistant.draft = null;
      state.snapshot.assistant.lastError = payload.message;
      state.snapshot.assistant.lastEvaluationOutcome = payload.outcome || "failed";
      state.snapshot.assistant.evaluatingSequence = null;
      renderAssistant(state.snapshot.assistant);
      break;
    case "assistant.state":
      state.snapshot.assistant = payload;
      renderAssistant(payload);
      break;
    default:
      break;
  }
  state.cursor = { streamId: envelope.streamId, sequence: envelope.sequence };
  state.snapshot.watermark = envelope.sequence;
  if (state.reconnectStartSequence !== null) state.replayedDuringReconnect += 1;
  updateWatermark();
}

async function fetchSnapshot() {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 3000);
  let response;
  try {
    response = await fetch("/v1/snapshot", {
      cache: "no-store",
      signal: controller.signal
    });
  } finally {
    clearTimeout(timeout);
  }
  if (!response.ok || !(response.headers.get("content-type") || "").includes("application/json")) {
    throw new Error(`Host snapshot unavailable (${response.status})`);
  }
  const snapshot = await response.json();
  if (snapshot.v !== 1 || !snapshot.streamId) throw new Error("Unsupported host protocol");
  return snapshot;
}

function openEventStream() {
  state.stream?.close();
  const cursor = `${state.cursor.streamId}:${state.cursor.sequence}`;
  const stream = new EventSource(`/v1/events?cursor=${encodeURIComponent(cursor)}`);
  state.stream = stream;
  stream.onopen = () => {
    state.lastHeartbeatAt = Date.now();
    setConnectionStatus("connected", "Connected to this Mac", "CAUGHT UP");
    const synthetic = state.snapshot?.session?.source === "syntheticInterview";
    const meeting = state.snapshot?.session?.purpose === "meeting";
    $("#modeRibbon").textContent = synthetic
      ? `GENERATED ${meeting ? "MEETING" : "INTERVIEW"} REPLAY · grounded in references · live response comparison`
      : meeting
        ? "LIVE MEETING · grounded Meeting Assistant · replayable SSE"
        : "LIVE INTERVIEW · host-owned assistant · replayable SSE";
    if (state.reconnectStartSequence !== null) {
      const resumedAfter = state.reconnectStartSequence;
      setTimeout(() => {
        if (state.stream !== stream || state.reconnectStartSequence !== resumedAfter) return;
        const replayed = state.replayedDuringReconnect;
        updateWatermark(replayed);
        showRecovery(
          "Back online · nothing lost",
          `Resumed after #${resumedAfter.toLocaleString()} and replayed ${replayed} event${replayed === 1 ? "" : "s"}.`,
          true
        );
        state.reconnectStartSequence = null;
        state.replayedDuringReconnect = 0;
      }, 300);
    } else {
      updateWatermark();
    }
  };
  stream.onerror = () => {
    if (state.stream !== stream || state.resyncing) return;
    if (state.reconnectStartSequence === null) {
      state.reconnectStartSequence = state.cursor.sequence;
      state.replayedDuringReconnect = 0;
    }
    setConnectionStatus("reconnecting", `Resuming after #${state.cursor.sequence.toLocaleString()}`);
    showRecovery("Connection interrupted", "The Mac keeps recording. Reconnecting…");
  };
  eventNames.forEach((name) => {
    stream.addEventListener(name, (event) => {
      try {
        applyEnvelope(JSON.parse(event.data));
      } catch (error) {
        console.error("Could not apply companion event", error);
        void resyncSnapshot("unreadable event");
      }
    });
  });
  stream.addEventListener("heartbeat", () => {
    state.lastHeartbeatAt = Date.now();
  });
}

async function resyncSnapshot(reason) {
  if (state.resyncing || state.mode !== "live") return;
  state.resyncing = true;
  state.stream?.close();
  setConnectionStatus("reconnecting", "Refreshing host snapshot", "RESYNCING");
  showRecovery("Refreshing live state", `${reason}; requesting an atomic snapshot from the Mac…`);
  try {
    const snapshot = await fetchSnapshot();
    renderSnapshot(snapshot);
    openEventStream();
  } catch (error) {
    setTimeout(() => { state.resyncing = false; void resyncSnapshot(reason); }, 1000);
    return;
  }
  state.resyncing = false;
}

async function enterLiveMode() {
  const snapshot = await fetchSnapshot();
  state.mode = "live";
  $("#previewControls").hidden = true;
  renderSnapshot(snapshot);
  openEventStream();
}

function renderMockScenario(index) {
  const scenario = mockScenarios[index];
  state.mockGeneration += 1;
  $("#pinButton").classList.remove("is-active");
  const suggestion = {
    id: `mock-answer-${state.mockGeneration}`,
    basedOnSequence: 2_487 + state.mockGeneration,
    question: scenario.question,
    preamble: scenario.preamble,
    beats: scenario.beats,
    citations: scenario.citations || [{ label: "Reference", path: scenario.citation }],
    grounding: scenario.grounding || "localReferences",
    confidence: "high",
    generatedAt: new Date().toISOString(),
    generationMilliseconds: scenario.generationMilliseconds || 640,
    trigger: "partialTranscript",
    totalLatencyMilliseconds: scenario.totalLatencyMilliseconds || 1_440,
    topicID: `mock-topic-${state.mockGeneration}`,
    replyNumber: state.mockGeneration,
    topicNumber: state.mockGeneration
  };
  state.mockHistory = [suggestion, ...state.mockHistory].slice(0, 4);
  $("#transcriptQuestion").textContent = scenario.question.replaceAll("“", "").replaceAll("”", "");
  $("#partialWords").textContent = scenario.candidateStart;
  renderMockHistory();
}

function renderMockHistory() {
  renderAssistant({
    phase: "ready",
    suggestion: state.mockHistory[0] || null,
    suggestionHistory: state.mockHistory,
    pinnedSuggestionID: $("#pinButton").classList.contains("is-active")
      ? state.mockHistory[0]?.id
      : null
  }, false);
}

function enterMockMode() {
  state.mode = "mock";
  state.mockHistory = [];
  state.mockGeneration = 0;
  $("#modeRibbon").textContent = "STANDALONE PREVIEW · simulated events (start the Swift app for live mode)";
  setConnectionStatus("disconnected", "Not connected", "PREVIEW");
  $("#previewControls").hidden = false;
  renderMockScenario(0);
}

function testReconnect() {
  if (state.mode !== "live") {
    setConnectionStatus("reconnecting", "Simulating retry · 1.0 s");
    showRecovery("Connection interrupted", "Simulating host-side capture continuing…");
    setTimeout(() => {
      setConnectionStatus("disconnected", "Not connected", "PREVIEW");
      showRecovery("Back online · nothing lost", "Simulated replay completed.", true);
    }, 1600);
    return;
  }
  if (state.reconnectStartSequence !== null) return;
  state.reconnectStartSequence = state.cursor.sequence;
  state.replayedDuringReconnect = 0;
  state.stream?.close();
  setConnectionStatus("reconnecting", `Paused after #${state.cursor.sequence.toLocaleString()}`);
  showRecovery("Connection interrupted", "The Mac keeps recording. Reconnecting with the saved cursor…");
  setTimeout(openEventStream, 1600);
}

async function sendCommand(type, suggestionID = null, settings = {}) {
  if (state.mode !== "live") return { applied: true, message: "Preview action applied" };
  const key = globalThis.crypto?.randomUUID?.() || `cmd-${Date.now()}-${Math.random()}`;
  const body = JSON.stringify({ type, suggestionID, ...settings });
  let lastError;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      const response = await fetch("/v1/commands", {
        method: "POST",
        headers: { "content-type": "application/json", "idempotency-key": key },
        body
      });
      if (!response.ok) throw new Error(`Command failed (${response.status})`);
      return await response.json();
    } catch (error) {
      lastError = error;
      if (attempt === 0) await new Promise((resolve) => setTimeout(resolve, 350));
    }
  }
  throw lastError;
}

function bindControls() {
  const endScrollDrag = () => {
    document.querySelectorAll('[data-pointer-active="true"]').forEach((element) => {
      element.dataset.pointerActive = "false";
    });
  };
  document.addEventListener("pointerup", endScrollDrag);
  document.addEventListener("pointercancel", endScrollDrag);
  const updateAssistance = async (event) => {
    if (state.assistanceCommandPending) return;
    const translation = $("#translationControl");
    const replies = $("#repliesControl");
    const settings = event.target === translation
      ? {languageAssistanceMode: translation.checked ? (replies.checked ? "translationAndReplies" : "translation") : "off"}
      : {replySuggestionsEnabled: replies.checked};
    state.assistanceCommandPending = true;
    translation.disabled = replies.disabled = true;
    $("#assistanceControlStatus").textContent = "Updating…";
    try {
      const result = await sendCommand("setAssistance", null, settings);
      if (!result.applied) throw new Error(result.message);
      $("#assistanceControlStatus").textContent = "";
    } catch (error) {
      $("#assistanceControlStatus").textContent = error.message;
    } finally {
      state.assistanceCommandPending = false;
      translation.disabled = replies.disabled = false;
      renderAssistant(state.snapshot?.assistant);
    }
  };
  $("#translationControl").addEventListener("change", updateAssistance);
  $("#repliesControl").addEventListener("change", updateAssistance);
  $("#readingSizeControl").addEventListener("click", (event) => {
    const large = $(".teleprompter").classList.toggle("large-reading");
    event.target.setAttribute("aria-pressed", String(large));
    event.target.textContent = large ? "Standard text" : "Larger text";
    renderLanguageConversation();
  });
  $("#tryFirst").addEventListener("click", () => {
    state.tryFirst = !state.tryFirst;
    state.revealedTopic = null;
    state.replyFocus = false;
    renderAssistant(state.snapshot?.assistant);
  });
  $("#replyFocusControl").addEventListener("click", () => {
    state.replyFocus = !state.replyFocus;
    renderAssistant(state.snapshot?.assistant);
  });
  function openCitation(path) {
    if (!path) {
      showToast("Citation metadata unavailable");
      return;
    }
    try {
      const url = new URL(path);
      if (url.protocol === "http:" || url.protocol === "https:") {
        window.open(url.href, "_blank", "noopener,noreferrer");
        return;
      }
    } catch {}
    showToast(path);
  }

  $("#connectionButton").addEventListener("click", (event) => {
    event.stopPropagation();
    const popover = $("#connectionPopover");
    popover.hidden = !popover.hidden;
    $("#connectionButton").setAttribute("aria-expanded", String(!popover.hidden));
  });
  document.addEventListener("click", (event) => {
    if (!event.target.closest("#connectionPopover") && !event.target.closest("#connectionButton")) {
      $("#connectionPopover").hidden = true;
      $("#connectionButton").setAttribute("aria-expanded", "false");
    }
  });
  $("#simulateDropButton").addEventListener("click", testReconnect);
  $("#popoverDropButton").addEventListener("click", testReconnect);

  $("#assistantToggle").addEventListener("change", async (event) => {
    const active = event.target.checked;
    try {
      const result = await sendCommand(active ? "resumeSuggestions" : "pauseSuggestions");
      showToast(result.message);
      if (state.mode === "mock") {
        if (active) renderMockHistory();
        else renderAssistant({
          phase: "ready",
          suggestion: state.mockHistory[0] || null,
          suggestionHistory: state.mockHistory
        }, true);
      }
    } catch (error) {
      event.target.checked = !active;
      showToast(error.message);
    }
  });

  $("#nextMomentButton").addEventListener("click", () => {
    state.mockIndex = (state.mockIndex + 1) % mockScenarios.length;
    renderMockScenario(state.mockIndex);
    showToast("New simulated answer outline");
  });
  $("#previewWebSearchButton").addEventListener("click", () => {
    const index = mockScenarios.findIndex((scenario) => scenario.isWebSearchPreview);
    if (index < 0) return;
    state.mockIndex = index;
    renderMockScenario(index);
    showToast("Simulated web-search result · no API call");
  });
  document.addEventListener("keydown", (event) => {
    if (state.mode === "mock" && event.key.toLowerCase() === "n" && !event.metaKey && !event.ctrlKey && !event.altKey) {
      $("#nextMomentButton").click();
    }
    if (state.mode === "mock" && event.key.toLowerCase() === "w" && !event.metaKey && !event.ctrlKey && !event.altKey) {
      $("#previewWebSearchButton").click();
    }
  });

  $("#pinButton").addEventListener("click", async (event) => {
    const button = event.currentTarget;
    const isPinned = button.classList.contains("is-active");
    const suggestionID = state.currentSuggestion?.id;
    try {
      const result = await sendCommand(isPinned ? "unpinSuggestion" : "pinSuggestion", suggestionID);
      if (result.applied) button.classList.toggle("is-active", !isPinned);
      showToast(result.message);
    } catch (error) {
      showToast(error.message);
    }
  });

  $("#dismissButton").addEventListener("click", async () => {
    const suggestionID = state.currentSuggestion?.id;
    try {
      const result = await sendCommand("dismissSuggestion", suggestionID);
      if (state.mode === "mock" && result.applied) {
        state.mockHistory = state.mockHistory.filter((item) => item.id !== suggestionID);
        renderMockHistory();
      }
      showToast(result.message);
    } catch (error) {
      showToast(error.message);
    }
  });

  async function copySuggestion(suggestion) {
    if (!suggestion) return;
    const answerParts = [outlineText(suggestion)];
    if (suggestion.grounding === "generalKnowledge" || !(suggestion.citations || []).length) {
      answerParts.unshift("NO LOCAL SUPPORTING MATERIAL — Approach-oriented outline; no unverified personal experience claimed.");
    }
    try {
      await navigator.clipboard.writeText(answerParts.join("\n\n"));
      showToast("Copied answer outline");
    } catch {
      showToast("Copy is unavailable in this browser");
    }
  }

  $("#copyButton").addEventListener("click", async () => {
    await copySuggestion(state.currentSuggestion);
  });
  $("#answerHistory").addEventListener("click", async (event) => {
    const copyButton = event.target.closest("[data-copy-suggestion-id]");
    if (copyButton) {
      const suggestion = state.visibleSuggestions.find(
        (item) => item.id === copyButton.dataset.copySuggestionId
      );
      await copySuggestion(suggestion);
      return;
    }
    const citationButton = event.target.closest("[data-citation-path]");
    if (citationButton) {
      openCitation(citationButton.dataset.citationPath);
    }
  });
  $("#webCitations").addEventListener("click", (event) => {
    const citationButton = event.target.closest("[data-citation-path]");
    if (citationButton) openCitation(citationButton.dataset.citationPath);
  });
  $("#sourceCitation").addEventListener("click", () => {
    openCitation(state.currentCitationPath);
  });
  $("#costButton").addEventListener("click", () => $("#costDialog").showModal());
}

function updateElapsedTime() {
  let elapsed = state.mockElapsedSeconds;
  const startedAt = state.snapshot?.session?.startedAt;
  if (state.mode === "live") {
    const endedAt = state.snapshot?.session?.endedAt;
    const end = endedAt ? new Date(endedAt).getTime() : Date.now();
    elapsed = startedAt ? Math.max(0, Math.floor((end - new Date(startedAt).getTime()) / 1000)) : 0;
  } else {
    state.mockElapsedSeconds += 1;
  }
  const minutes = Math.floor(elapsed / 60);
  const seconds = String(elapsed % 60).padStart(2, "0");
  $("#elapsedTime").textContent = `${minutes}:${seconds}`;
  updateTopicElapsedTime();
}

async function initialize() {
  bindControls();
  window.addEventListener("resize", scheduleCurrentStageFit);
  window.addEventListener("resize", renderLanguageConversation);
  setConnectionStatus("reconnecting", "Finding PermanentUnderclass on this Mac", "CONNECTING");
  try {
    await enterLiveMode();
  } catch (error) {
    console.info("Native host unavailable; using standalone prototype", error);
    enterMockMode();
  }
  updateElapsedTime();
  setInterval(updateElapsedTime, 1000);
  setInterval(() => {
    if (
      state.mode === "live"
        && state.stream?.readyState === EventSource.OPEN
        && state.lastHeartbeatAt
        && Date.now() - state.lastHeartbeatAt > 15_000
        && state.reconnectStartSequence === null
    ) {
      testReconnect();
    }
  }, 2500);
}

void initialize();

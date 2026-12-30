const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { runInNewContext } = require("node:vm");
const { test } = require("node:test");

const app = readFileSync(resolve(__dirname, "../../Prototypes/LiveAssistant/app.js"), "utf8");
function readFunction(name, context = {}) {
  const start = app.indexOf(`function ${name}(`);
  const end = app.indexOf("\nfunction ", start);
  assert.ok(start >= 0 && end > start);
  return runInNewContext(`${app.slice(start, end)}; ${name}`, context);
}

const heading = readFunction("recallHeadingFor");
test("Recall distinguishes local sources, low confidence and uncited cues", () => {
  const local = { grounding: "localReferences", citations: [{ path: "notes.md" }] };
  assert.equal(heading(local), "RECALL · LOCAL REFERENCE");
  assert.equal(heading({ ...local, citations: [] }), "RECALL · NO CITED REFERENCE");
  assert.equal(heading({ ...local, confidence: "low" }), "RECALL · LOW CONFIDENCE");
  assert.equal(heading({ grounding: "generalKnowledge" }), "RECALL · NO CITED REFERENCE");
});

test("Instant draft preserves mode and line breaks and never shows as verified", () => {
  const state = { snapshot: { session: { answerMode: "recall" } } };
  const draft = readFunction("draftSuggestionFor", { state });
  const text = "Chose caching.\nAgent implemented.\nCompared two screenshots.";
  const cue = draft({ text });
  assert.equal(cue.answerMode, "recall");
  assert.equal(cue.preamble, text);
  assert.equal(heading(cue), "RECALL · UNVERIFIED DRAFT");
  state.snapshot = null;
  assert.equal(draft({ text }).answerMode, "grounded");
});

test("Reply pulse ignores streaming updates, older replies and reduced motion", () => {
  const state = { latestReplyNumber: 0 };
  let reduced = false;
  const window = { matchMedia: () => ({ matches: reduced }) };
  const highlight = readFunction("highlightReply", { state, window });
  let pulses = 0;
  const panel = { animate() { pulses++; return { cancel() {} }; } };
  highlight(panel, 1);
  highlight(panel, 1);
  highlight(panel, 2);
  highlight(panel, 1);
  assert.equal(pulses, 2);
  reduced = true;
  highlight(panel, 3);
  assert.equal(pulses, 2);
  assert.equal(state.latestReplyNumber, 3);
});

test("reply timeout is visible and clears on the next request", () => {
  const status = readFunction("replyStatus", { replyTimedOut: readFunction("replyTimedOut") });
  const session = { isListening: true, assistantAvailable: true };
  const assistant = { phase: "idle", lastEvaluationOutcome: "timedOut" };
  assert.match(status(assistant, session), /Reply timed out/);
  session.isListening = false;
  assert.doesNotMatch(status(assistant, session), /still live/);
  assistant.phase = "working";
  assert.equal(status(assistant, session), "Preparing a reply…");
  assistant.phase = "ready";
  assert.doesNotMatch(status(assistant, session), /timed out/);
});

test("Try first is available only for Grounded interview replies", () => {
  const available = readFunction("practiceAvailable");
  const session = { purpose: "interview", answerMode: "grounded", replySuggestionsEnabled: true };
  assert.equal(available(session), true);
  assert.equal(available({...session, purpose: "meeting"}), false);
  assert.equal(available({...session, answerMode: "recall"}), false);
  assert.equal(available({...session, replySuggestionsEnabled: false}), false);
  assert.equal(available({...session, languageAssistanceMode: "translationAndReplies"}), false);
});

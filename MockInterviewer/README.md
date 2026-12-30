# Mock Interviewer

A small, standalone native macOS app for **advance interview practice**. A blind
AI interviewer speaks through your normal speakers (or headphones) and listens
to your microphone, one question at a time.

It is deliberately independent of PermanentUnderclass (PU):

- Its own Swift package (`MockInterviewer/Package.swift`) with **no
  dependencies** and no reference to the parent package. Building or testing it
  never builds PU or its FluidAudio/WhisperKit/Hummingbird dependencies.
- Its own bundle identifier `com.newtypekk.mockinterviewer`, defaults domain,
  Keychain service, and support folder
  `~/Library/Application Support/MockInterviewer/`.
- **No shared session channel** with PU: no IPC, no local server, no shared
  files, no pasteboard, and no text, events or state passed between them. The
  interviewer's voice is ordinary speaker output. If you run PU at the same
  time, PU must capture and recognize that audio on its own, as it would for
  any other meeting app.
- The interviewer is **blind**. It only receives the interviewer profile, the
  duration, an optional job description and an optional public resume, all
  chosen explicitly on the setup screen, plus your mic audio during your
  turns. It never sees your PU library, prep notes, suggested answers, prior
  sessions or live help. Files in PU data folders are refused.

## Build, test and launch

```sh
cd MockInterviewer
./scripts/test.sh          # offline tests (synthetic fixtures; no network/mic/Keychain writes)
./scripts/build-app.sh     # -> MockInterviewer/.build/MockInterviewer.app
./scripts/run-app.sh       # build, quit any previous Mock Interviewer, open
```

`build-app.sh release` builds an optimized bundle. It signs with the first
Developer ID Application identity it finds, or ad hoc. Set
`MOCK_INTERVIEWER_SIGNING_IDENTITY` to choose one. With an ad hoc signature,
macOS may ask for microphone access again after each rebuild. `run-app.sh`
quits only a previous Mock Interviewer instance and leaves other apps running.

`swift run mock-interviewer` also works for quick checks. Without the bundle,
macOS attributes the microphone permission to your terminal.

## Setup

1. **OpenAI key**. Use **Add key…** for a separate Mock Interviewer key (the default).
   Or turn on **Use PermanentUnderclass’s OpenAI key** to read its saved
   OpenAI Keychain item. macOS may ask for access. Usage is billed to the
   selected key. Save or rotate that key in PermanentUnderclass under
   Settings → API Keys. Choose **Retry** to refresh its status. The app
   reads it again when practice starts. A missing or inaccessible key stops
   practice. No other key is tried. Switch off to use the previous separate
   key. No credentials are copied or removed by switching. Environment-only
   keys, other providers and practice materials are outside this option. Error messages pass through a redactor.
2. **Interviewer profile**: editable Markdown files in
   `~/Library/Application Support/MockInterviewer/Profiles/`. The first run
   adds **Generic Technical Screener**, which probes ownership, tradeoffs,
   evidence and testing, one question at a time. Use **Edit…** or **New…**, or
   edit the `.md` files in any editor and press **Reload**. The first `# `
   heading becomes the profile name.
3. **Duration**: 5–50 minutes. A Realtime session can last at most 60 minutes.
4. **Answer ends**:
   - **Manual** (default). Your turn ends only when you press **Space** or
     **Finish answer**, so long thinking pauses are safe.
   - **Patient auto**. Uses server `semantic_vad` with `eagerness: low`, plus a
     2 s client patience window that restarts whenever you speak again. Space
     still finishes immediately.
5. **Optional context**: a job description and/or a *public* resume, as `.md`
   or `.txt` (40,000 characters at most). They are **not remembered** and must
   be chosen again for each practice. Their text is sent as fenced
   *reference data*, and the interviewer is told to ignore any instructions
   written inside them.
6. Read **What leaves this Mac**. This disclosure is generated from the same
   data that is sent. Tick **I have read what will be sent**, then click
   **Start practice**. Return does not start a practice. The tick is bound,
   in memory only, to exactly what you reviewed: the profile file and its full
   Markdown, each document's name and full text, the duration, provider,
   model and transcription choice. Any change clears it, even an edit that
   keeps the same length. At Start, the selected profile is re-read from disk
   and compared again; if anything differs or the file is gone, the practice
   does not start and you are asked to review again. A missing profile never
   falls back to another one. The consent record is never saved, displayed or
   logged.

Profiles must be regular `.md` files stored directly in the profiles folder.
Symbolic links, links to other files or folders, a symlinked profiles folder,
and non-regular files are refused or skipped.

## During practice

The window shows the state (interviewer speaking / thinking / listening),
the elapsed and planned time, a mic level meter, **Finish answer (Space)** and
**End practice (Esc)**. Space while the interviewer is speaking skips the
rest of its turn: the response is cancelled and truncated to what you heard.
No feedback, hints or transcript appear during practice.

When the planned time is up, you finish your current answer and the
interviewer closes in a sentence or two. If the session runs 3 minutes past the
plan, it ends automatically.

## After practice

The review screen offers **Get written feedback** (optional, text only, from the
same session), a transcript of the interviewer's questions (and your answers if
you turned on transcription in Advanced settings), and a timeline. **Close and
discard** drops everything. No recording, transcript or feedback is saved.

## Echo, duplicate turns, errors and cleanup

- **Echo**: the mic is forwarded only while it is your turn. While the
  interviewer speaks, and for a configurable echo guard afterwards (600 ms by
  default), mic audio is dropped. `input_audio_buffer.clear` discards
  anything left in the input buffer before you start answering. Server
  `interrupt_response` is off, so speaker echo can never barge in.
  Headphones also work: PU's system-audio capture still hears the output.
- **Duplicate turns**: only one interviewer response can be in flight.
  Repeated Space presses are ignored, late VAD commits are ignored, and any
  response the client did not request is cancelled by ID. Audio from cancelled
  responses is dropped.
- **Errors**: expected races (`input_audio_buffer_commit_empty`,
  `response_cancel_not_active`, `conversation_already_has_active_response`)
  are ignored. A failed or rejected interviewer response hands the turn back
  to you ("Press Finish to ask again"). Connection loss stops the practice.
  The connection times out after 15 s.
- **Cleanup**: when practice ends, the mic, speaker, tick timer and turn timers
  stop right away. The elapsed time freezes at the practice length. Only the
  connection stays open, for optional feedback. Closing the review, a failure,
  or quitting the app also closes the WebSocket. Ending while the microphone
  permission prompt is open cancels the start, and a close that races the
  connection handshake still closes the socket. The provider drops its copy of
  the API key once the handshake has started.
- **Device changes**: if the mic or speaker cannot restart after a device
  change, practice stops with a message to check System Settings → Sound.
  The error is not ignored.

## Provider seam

`InterviewVoiceProvider` (in `MockInterviewerCore/ProviderTypes.swift`) is the
only boundary between the turn controller and a backend. It uses normalized
commands and events: append/commit/clear input, create/cancel response,
truncate, plus session-ready, speech, audio, transcript, done, error and closed
events. `OpenAIRealtimeProvider` implements it with the OpenAI Realtime API's
native speech-to-speech over WebSocket (`gpt-realtime-2.1`, 24 kHz PCM16). A
Gemini Live provider can implement the same protocol. It appears in the
picker but is disabled.

Official OpenAI docs used (verified 2026-12-19):

- https://developers.openai.com/api/docs/guides/realtime-websocket
- https://developers.openai.com/api/docs/guides/realtime-conversations
- https://developers.openai.com/api/docs/guides/realtime-vad
- https://developers.openai.com/api/reference/resources/realtime/client-events
- https://developers.openai.com/api/reference/resources/realtime/server-events
- https://developers.openai.com/api/docs/models/gpt-realtime-2.1

## Comparing external-audio latency with PermanentUnderclass

The two apps never exchange data, so latency has to be measured from the
outside. Don't assume PU shows millisecond timestamps, and Mock Interviewer's
own times only cover its side. Use an **independent clock** that sees both
sides at once:

- **Recommended:** a screen recording (QuickTime, 60 fps) with system audio,
  or a phone video at 60 fps or more, that captures both windows and the
  speaker sound. Step through the frames afterwards.
- **Rougher:** a stopwatch in your hand. Reaction time adds about
  ±200–300 ms, so average several runs.

For each interviewer question, read these off the recording:

1. **A — audible start:** the first frame where the interviewer's voice is
   actually heard in the recording's audio. Do not use the *Interviewer
   speaking* label: it changes when audio arrives from the provider, before
   it is played.
2. **B — audible end:** the last frame with interviewer speech.
3. **C — PU first text:** the first frame where PU shows any of that
   question's text.
4. **D — PU completed turn:** the frame where PU shows the finished question
   (and **E**, its first reply cue, if cues are on).

First-text latency is C − A, turn latency is D − B, and cue latency is E − B.

### No-cost baseline (offline)

Run PU in a **local-only configuration**: local Whisper or Parakeet
transcription, no OpenAI live transcription, and response cues/suggestions
and translation **off** (or Privacy Lock on). Any cloud feature in PU can
spend money and adds network latency. Then press **Play speaker check** in
Mock Interviewer. It speaks a fixed question with the local system voice and
uses no network or API. Measure B → D with the independent clock, 3–5 times.
The *start/finish* times it shows are synthesizer callbacks, not times
measured at the speaker.

### Live run (uses your OpenAI key)

Start a practice and record it the same way. Use the PU configuration you
actually want to evaluate. A live Mock Interviewer session always costs
OpenAI usage, and a PU configuration with cloud features costs PU usage too.
The review **Timeline** uses this Mac's clock and labels each entry with
what it really measures:

- *First interviewer audio received from provider (not yet audible)*:
  network arrival, before any sound.
- *Interviewer audio reached output device (estimated)*: when the first
  buffer was queued on the idle player, plus the device's reported output
  latency. This is an estimate, not a measurement at the speaker.
- *Interviewer audio finished playing (player-reported)*: the audio player's
  completion callback for the last buffer.

`Interviewer turn requested` → *first audio received* is the interviewer
model's own latency. It is not part of PU's latency. For PU comparisons, use
the A–E frames from the recording.

Keep the same output device, volume and PU capture mode across runs.
Speakers, headphones and Bluetooth have different output latency.

## Limitations and untested behavior

- No live provider call, real microphone, or real speaker path was exercised
  by the automated tests. They use synthetic event fixtures and a fake
  WebSocket. Untested: real Realtime latency, semantic VAD behavior with long
  pauses, voice quality, AVAudioEngine behavior on device changes or Bluetooth
  devices, and PU's recognition of the output.
- Space works only while the Mock Interviewer window is focused. There is no
  global hotkey, by design, to avoid conflicts with PU.
- Context files must be Markdown or plain text (no PDF).
- Gemini Live is not implemented yet. Only the seam exists.
- Feedback reuses the practice session, so it needs the connection to stay
  open. If the connection was lost, no feedback is available.

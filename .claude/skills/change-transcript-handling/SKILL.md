---
name: change-transcript-handling
description: Change how dispatcher speech appears in the call screen (live preview, when a transcript becomes a bubble, merging, filtering). Use for transcript timing, thresholds or display bugs.
---

# Change transcript handling

All of it is in `SOSolutions/Chat/ChatViewTest.swift`; the server only sends
`{"type":"transcription","transcript":…,"isFinal":bool,"role","callSid","confidence"}`
messages; `TwilioVoiceManager` reads `transcript` and `isFinal`.

Server-side Deepgram settings: `nova-2-phonecall`, interim results, `endpointing` 1500 ms,
`utterances` (see the server's `docs/ARCHITECTURE.md`).

| Piece | What it does |
| --- | --- |
| `onTranscriptionUpdate` handler in `startCall()` (≈ line 398) | Cleans text, updates the preview, restarts the silence timer |
| `isFinal` from Deepgram | **Main commit path:** `commitTranscript(force: true)` immediately |
| `silenceTimer` (2.5 s) | Interim text only: no new text for 2.5 s → `commitTranscript(force: false)`. Not started for text under 6 chars, so short replies arrive only via `isFinal` (or the commit at call end) |
| `commitTranscript(force:)` | Turns the preview into a dispatcher bubble; merges into the last bubble if it was < 5.0 s ago |
| `cleanedTranscriptPreview` | Normalizes whitespace etc. |
| `shouldShowLiveTranscript` (≥ 6 chars) / `shouldCommitTranscript` (≥ 12 chars) | Filters noise; `force: true` (final results) bypasses the commit threshold |

## Rules

- Add timers to `RunLoop.main` in `.common` mode so they fire while scrolling, and invalidate
  them when a new update arrives.
- **Call end keeps the last words** (visible when the dispatcher hangs up or the call fails;
  after the user's own hang-up the screen closes): `onChange(of: voiceManager.callEnded)` invalidates
  `silenceTimer` and commits the pending preview with `force: true`; text that arrives after
  the call ended is committed straight away instead of starting a timer. Keep both if you
  restructure the handler.
- Thresholds trade noise against lost short replies ("yes", "okay"). Lowering
  `shouldCommitTranscript` lets short answers through; say which you chose and why.
- Server-side timing (Deepgram endpointing) and app timing interact: changing one may need
  the other. Note it in the PR.

## Verify

Static checks, then a manual checklist on a device: short reply ("yes"), long reply with a
pause in the middle, two quick replies within 5 s (merge), reply then immediate hang-up.

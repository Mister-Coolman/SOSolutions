# Architecture map

Where things live in the iOS app and what to watch out for. The [README](../README.md)
covers features, setup and the overall system diagram; the server's own
`docs/ARCHITECTURE.md` (in `Mister-Coolman/SOSolutions-Server`) maps the backend. Keep this
file current: update it in any PR that changes structure.

## Modules

| Path | Owns |
| --- | --- |
| [`SOSolutions/SOSolutionsApp.swift`](../SOSolutions/SOSolutionsApp.swift) | `@main`; shows `rootView` |
| [`SOSolutions/Root/rootView.swift`](../SOSolutions/Root/rootView.swift) | Switches between home (`mainView`) and the call screen (`ChatViewTest`) via `inChat` |
| [`SOSolutions/AppView/mainView.swift`](../SOSolutions/AppView/mainView.swift) | Home: welcome name, number selection (presets, custom, contacts), call confirmation |
| [`SOSolutions/AppView/MedicalHistoryView.swift`](../SOSolutions/AppView/MedicalHistoryView.swift) | `MedicalProfile` model + editor; `MedicalProfile.loadSaved()` reads `medicalProfile.json` |
| [`SOSolutions/AppView/ContactPickerView.swift`](../SOSolutions/AppView/ContactPickerView.swift) | System contact picker wrapper |
| [`SOSolutions/Chat/ChatViewTest.swift`](../SOSolutions/Chat/ChatViewTest.swift) | **The call screen** (despite the name): messages, live transcript, composer, simplify, photo suggestions, hang-up |
| [`SOSolutions/Chat/VoIPView.swift`](../SOSolutions/Chat/VoIPView.swift) | `TwilioVoiceManager`: token, Twilio Voice SDK call, `/app` WebSocket, server POSTs, call state (`callEnded`, `dispatcherConnected`, `callFailed`) |
| [`SOSolutions/Chat/LocationManager.swift`](../SOSolutions/Chat/LocationManager.swift) | Best-accuracy fix within ~3.5 s, reverse-geocoded into a `LocationFix` (address, landmark, coordinates, accuracy; `spoken` for the dispatcher, `short` for the screen) |
| [`SOSolutions/Camera Testing/`](../SOSolutions/Camera%20Testing/) | **Production code** despite the folder name: `CameraPicker` and `FireworksService` (photo → 3 suggestions via the server) |
| [`SOSolutions/LLMEvaluator.swift`](../SOSolutions/LLMEvaluator.swift) | On-device simplifier (MLX, `LLMRegistry.qwen3_1_7b_4bit`, `enable_thinking: false`, temperature `0.2`, 20 s timeout, preloaded at app launch by `rootView`); one `LLMEvaluator.shared` so a retried call screen doesn't load a second copy |
| [`SOSolutions/AppAttestManager.swift`](../SOSolutions/AppAttestManager.swift) | App Attest key + 4-hour bearer token for server requests |
| [`SOSolutions/SecretsHelper.swift`](../SOSolutions/SecretsHelper.swift) | Config from xcconfig/Info.plist (`SERVER_BASE_URL`, `APP_API_KEY`, `PHONE_NUMBERS`), E.164 normalization, `serverRequest(url:)` (adds auth headers) |
| `SOSolutions/Info.plist`, `*.entitlements` | Usage descriptions live mostly in build settings (`INFOPLIST_KEY_*`); App Attest is in Release (`production`) but not Debug (see Sharp edges) |
| `ConfigExamples/` | Templates for the gitignored `SOSolutions/Configs/*.xcconfig` |
| `SOSolutionsTests/`, `SOSolutionsUITests/` | Xcode templates only; no real tests |

Packages (Swift Package Manager): `twilio-voice-ios` (product `TwilioVoice`) and
`mlx-swift-examples` (`MLXLLM` etc.). Versions are pinned in
`SOSolutions.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

## Data flow of a call

```text
mainView (confirm) ─► rootView.inChat = true ─► ChatViewTest.onAppear ─► startCall()
  ├─ MedicalProfile.loadSaved() → callback number; LocationManager → LocationFix (dispatcher dial waits ≤ 5 s for it)
  └─ TwilioVoiceManager.fetchToken()  (AppAttest authorize → GET /token)
       └─ makeCall(to:): WS /app?sessionId + "register"; TwilioVoiceSDK.connect(sessionId)
            └─ callDidConnect → POST /start-session (dial dispatcher)
WS messages ─► handleWebSocketMessage:
  transcription(transcript, isFinal) ─► onTranscriptionUpdate ─► preview; commitTranscript on final, 2.5 s silence, or call end
  speaking      ─► nowPlaying (banner), onSpeakingStateChange (late location); error + reason announcement-failed ─► onReplyFailed ─► bubble "Not delivered"
                   start (text) ─► onPlaybackStarted; next start / stop with no error ─► onPlaybackFinished ("Location sent")
  call-status / conference / server(registered) ─► status text, dispatcherConnected, hangUp on final states
  call-ending (reason) ─► finishHangUp() ─► hangUp(); with a reason, endNotice keeps the screen open
Socket drops ─► socketDropped() ─► isReconnecting ("Reconnecting…") ─► connectWebSocket ─► server(registered) clears it
Composer ─► deliver() ─► speak() ─► POST /speak  (409/fail → bubble marked "Not delivered", tap to retry)
Hang-up button ─► gracefulHangUp() ─► POST /end-call ─► wait for "call-ending" (45 s fallback) ─► callEnded ─► leave screen, or stay until Close if there's an endNotice
Failed before answer ─► callFailed ─► "Try again" ─► rootView keeps the draft, bumps callAttempt ─► .id() rebuilds ChatViewTest ─► startCall()
```

## State that matters (`TwilioVoiceManager`)

| Property | Meaning |
| --- | --- |
| `isConnected` | The app's own Twilio leg is up (not the dispatcher) |
| `dispatcherConnected` | Dispatcher answered: `call-status in-progress`, `participant-join callee-*`, `registered.calleeJoined`, or first transcript. Gates Send. |
| `callEnded` | Call is over for any reason; the call screen closes on it only after a user hang-up with no `endNotice` |
| `endNotice` | Set when the user hung up but the dispatcher may not know: `call-ending` reasons `not-answered`, `tts-failed`, `fallback-timeout`, a failed `/end-call` request (shown as `tts-failed`), or the app's own 45 s wait (shown as `fallback-timeout`; it normally fires before the server's), or the app's leg dropping with an error while hanging up. The screen stays open with it until Close. Not set when the dispatcher hangs up during the goodbye: that closes right away |
| `isReconnecting` | The `/app` socket dropped; cleared by the server's `registered`. The screen shows "Reconnecting…" over `callStatus` (which keeps updating underneath) only while the app's leg is up and the user isn't hanging up |
| `nowPlaying` | Text and target the server is playing into the call; drives the banner. Cleared when the socket drops, since its `stop` could be missed |
| `callFailed` | Call ended before the dispatcher answered and not by the user's hang-up (set in `hangUp()` when `!isEnding && !dispatcherConnected`). The call screen shows "Couldn't connect" with Try again; `rootView` bumps `callAttempt`, and `.id(callAttempt)` rebuilds `ChatViewTest` with a fresh manager that dials again |
| `currentSessionId` | Cleared by `hangUp()`; async callbacks compare against it so stale ones are ignored |

## Tests and verification

- No real unit or UI tests.
- [`.claude/skills/verify-change/static-checks.py`](../.claude/skills/verify-change/static-checks.py):
  plist parsing, `project.pbxproj` structure (every referenced object ID defined), bracket
  balance and conflict markers in Swift files, diff hygiene. Runs anywhere; no compile.
- Compiling and running need Xcode on a Mac. Calls, camera and App Attest need a real device.

## Sharp edges

- **Location reaches the dispatcher by voice only, by design.** The call goes to the PSAP
  over Twilio's PSTN, which carries no location data: NG911 (SIP with a PIDF-LO location
  body) isn't supported by Twilio, and there is no per-call emergency location in Twilio
  (an E911 address is registered on the calling number, and changing it takes ~30 min).
  So the location goes in the spoken intro (`/start-session`'s `location`, inside
  "They are located at … .") and as messages. `TwilioVoiceManager` holds the dispatcher dial
  until the location is final or 5 s after it was requested; coordinates go out if the
  address isn't ready, and a location that misses the intro is sent as a message once the
  dispatcher answers. "Send my location" takes a fresh fix; "Send a saved address" appears
  only when there's no current fix, lists the profile's addresses to pick from (they're
  unlabeled, so never call one "home"), and says it may not be where the user is. Never
  substitute a saved address silently: a wrong location is worse than none.
  - A request that joins a running lookup restarts its window, so a manual "Send my
    location" gets a sample from about the tap onward; the earlier best sample (up to 15 s
    old) is used only if no newer one comes, rather than "couldn't find your location".
  - `LocationFix.spoken` always ends with the coordinates, also when there's an address
    (an address alone can be wrong or vague) and when reverse geocoding fails (then it's
    coordinates only): "…; GPS latitude 42.6530 north, longitude 73.7570 west, accurate
    within 30 meters". Hemispheres are words so the voice doesn't read "minus"; 4 decimals
    is about 11 m.
  - `LocationManager` ignores fixes from before the lookup started (iOS hands over a cached,
    possibly hours-old fix first), and above 100 m accuracy (e.g. Precise Location off)
    gives the town only, not a guessed street. With reduced accuracy it asks for temporary
    full accuracy (`NSLocationTemporaryUsageDescriptionDictionary`, key `EmergencyCall`, in
    `Info.plist`).
  - A late location is sent after the server's intro (when speaking stops, or 10 s after
    the answer), never before it. If the intro with the location hasn't started 10 s after
    the answer, or the server reports it failed, the location is sent as a message.
  - "Location sent" appears only once the dispatcher heard it to the end (the server's
    `speaking` events, see `onPlaybackFinished`), never on the answer or a `/speak` 200,
    which only means queued (`/end-call` drops the queue). An item that straddles a
    WebSocket reconnect is never confirmed. Limits: the server's 45 s fallback (no
    announcement end/fail from Twilio) counts as played; with the older server, an intro
    Twilio rejected as it started still counts as played (the 10 s check covers only an
    intro that never started). A failed location message is retried once automatically
    (and shown as not delivered if the call ended before the retry). With no fix in time,
    a second lookup runs for up to 15 s and its result is sent as a message.

- **Cloud sessions can't build.** Linux VM, no Swift. Changes from the cloud are unverified
  until someone builds on a Mac.
- **No shared Xcode scheme** is committed; `xcodebuild -scheme` depends on a locally
  auto-created one.
- **File-system-synchronized groups:** every file under `SOSolutions/` is compiled or bundled
  automatically, except the target's `membershipExceptions` (currently `Info.plist`); there
  are no per-file entries in `project.pbxproj`. Deleting a file removes it from the build;
  adding a stray image ships it in the app.
- **Swift settings:** Swift 5 language mode, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`,
  approachable concurrency on, iOS 26.2 deployment target. Types are main-actor by default.
- **`fullScreenCover` (camera) can fire the call screen's `onDisappear`.** Never end the call
  or tear down call state in `onDisappear`.
- **The call screen must outlive the call.** `TwilioVoiceManager` is a `@StateObject` of
  `ChatViewTest`; leaving the screen early deallocates it and can strand a live call. Hang-up
  waits for `callEnded` before setting `inChat = false`.
- **Twilio event names:** call status `in-progress` (not "answered"), `completed`, `busy`,
  `no-answer`, `failed`, `canceled`; conference `conference-start`, `participant-join`, ….
- **Check HTTP status, not just errors.** `URLSession` reports 4xx/5xx as success; every
  server call must check the status and surface failure (a lost 911 reply is the worst bug
  this app can have).
- **xcconfig comments:** `//` starts a comment, so URLs are written `https:/$()/host`.
- **Simulators lack App Attest;** they send only `X-App-Key` and stop working if the server
  requires attestation.
- **Free personal team; App Attest is Release-only.** The project is developed on a free
  personal team (`DEVELOPMENT_TEAM` in `project.pbxproj` is the author's own team ID, not a
  paid one), and personal teams can't sign the App Attest capability. So
  `SOSolutionsDebug.entitlements` has no App Attest key and `SOSolutions.entitlements` (Release)
  keeps it as `production` for a future paid team. Debug builds fail attestation at runtime;
  `AppAttestManager` backs off 15 min and requests carry only `X-App-Key`. Don't add the
  capability back to Debug, and the server must not require attestation, until there's a paid
  team (README "App Attest").
- **Twilio "Failed to connect (code)"** shows the Voice SDK error code. 20103 means the
  server's `TWILIO_API_KEY` doesn't match `TWILIO_ACCOUNT_SID`, or the account is suspended or
  out of funds.
- **Accessibility is part of the call flow.** Users may rely on VoiceOver or a braille
  display. Chat bubbles are single VoiceOver elements labeled "Dispatcher:" / "You:" with the
  tap action exposed (`bubbleAccessibilityLabel`, `.accessibilityAction`), and each new
  dispatcher bubble is announced, queued so announcements don't cut each other off
  (`announceDispatcher`, `announce`), and so is a reply that wasn't delivered (`markFailed`).
  Bubbles also offer a "Copy" action. Icon-only buttons
  need an `accessibilityLabel`. Keep these when changing the chat UI.
- **Haptics are alerts.** Deaf users notice vibration, not sound: the call screen vibrates
  when the dispatcher answers, on new dispatcher speech (`dispatcherSpeechTick`), when a reply
  fails, and when the call ends (`.sensoryFeedback` on `ChatViewTest`). Hang-up asks for
  confirmation while the call is live. iOS mutes haptics while recording unless the audio session sets
  `allowHapticsAndSystemSoundsDuringRecording`; `TwilioVoiceManager.allowHapticsDuringCall`
  sets it on ringing and connect, on top of Twilio's own session setup.
- **Call status text is user-facing.** `TwilioVoiceManager.updateStatus` strings show in the
  header; keep them plain ("Calling…", "Ringing…", "Connected to dispatcher"). Pre-answer
  statuses (start-session reply, `ringing`, conference start, app leg connect) are guarded
  by `dispatcherConnected` so a late Twilio event can't overwrite "Connected to dispatcher".
  A failure before the call starts (token, setup, no number) goes through `failBeforeCall`,
  which ends the call so the screen shows the error and a Close button.
- **iOS 26 dialogs and colors.** `confirmationDialog` renders as a popover and drops its
  `.cancel` button, so the hang-up confirmation is an `.alert`. In light mode
  `secondarySystemBackground` is the same grey as the `systemGroupedBackground` screen; use
  `secondarySystemGroupedBackground` for cards and dispatcher bubbles on it.
- **Very large text on the call screen.** The header switches to a stacked layout when
  `dynamicTypeSize.isAccessibilitySize` and is capped at `.accessibility2` (and collapses to a
  single `.xxxLarge` row while the keyboard is open); `locationBar` shrinks to one line while the
  keyboard is open and restores its full status + buttons on dismiss; `suggestionsView` (all three
  photo descriptions in a height-capped `ScrollView`) and `profileAutofillBar` cap both Dynamic Type
  and total card height relative to the available height above the keyboard so they cannot cover
  `messageList`. Anything placed outside the message list's `ScrollView` must have a height cap, or
  it can push hang-up, the newest message, or the composer off screen.
- **One on-device model for the app.** `LLMEvaluator.shared` is preloaded on app launch in
  `rootView` (before the first call) and shared by every call screen;
  concurrent `load()` calls share one in-flight load. `modelConfiguration` uses
  `ModelConfiguration(id: "Mister-Coolman/sosolutions-qwen3-1.7b-4bit")` (~924 MB 4-bit MLX
  multi-task LoRA SFT fine-tune of `Qwen/Qwen3-1.7B`) with
  `additionalContext: ["enable_thinking": false]` so Qwen 3 skips `<think>` blocks and
  outputs the rewrite directly with a compact 65-token system prompt; swapping to another
  Qwen 3 1.7B MLX model only changes `modelConfiguration`. `generate()` runs at
  temperature `0.2` with a 20 s timeout (`generationTimeout`), resets `running` in a `defer`,
  and records failures in `lastError` (leaving `output` empty) so `ChatViewTest` keeps the
  dispatcher's original text visible and shows "Unable to simplify (tap to retry)" in the
  bubble footnote instead of raw error text. `LLMEvaluator.classifyMedicalAutofill` also
  uses the loaded model (temperature `0.0`, 40-token cap, 8 s timeout, preempted whenever
  user-triggered `generate()` runs) to classify which `MedicalProfile` fields a finalized
  dispatcher message asks for (`about_caller: true` only; `.address` is excluded because
  `locationBar` already handles GPS and unlabeled saved addresses);
  `MedicalProfile.autofillReply(for:)` then formats the exact saved strings deterministically into a height-capped suggestion card
  above the composer (never auto-sends, never fabricates "none" for empty fields).
- **Status vs activity on the call screen.** The status line is always the connection state
  (`callStatus`, or "Reconnecting…"); what's happening (the app reading the user's reply
  aloud, a photo being analyzed, an error) goes in the banner. The server's `speaking` event
  means the app's speech is playing into the call (the intro, a reply, or the goodbye), never
  the dispatcher talking. The server doesn't label which, so `speakingText(for:)` matches
  the text: a user message, or the fixed openings of `playIntroMessage` and `/end-call` in
  `server.js`. If that wording changes there, change it here too; until then the banner
  falls back to general text. After the call ends, failed replies say "Not delivered" with
  no retry and aren't buttons.
- **Only the current socket may reconnect.** `socketDropped` ignores a socket that was closed
  or replaced: it reports its own failure too, and used to open a second connection.
- **Home screen numbers:** saved numbers scroll in one row; Custom and Contacts sit on their
  own row so they're always visible.
- **Phone numbers:** dial with E.164 (`SecretsHelper.normalizeToE164`), show with
  `SecretsHelper.displayFormat` ("+1 (518) 555-1234"; non-NANP numbers unchanged).
- **Medical profile:** edits autosave; Cancel restores the profile as it was when the sheet
  opened. `dateOfBirthSet` is false until the user picks a date in the picker (showing it
  with a placeholder date doesn't count; older saved files decode as
  set). Allergy/illness rows use `safeBinding` so deleting a row can't index out of range.
- **Contact picker + "Custom" chip:** switching to Custom clears the number field, so a
  contact picked from another chip, or the custom number of the call just left, goes through
  `pendingCustomNumber` (`mainView`).
- **Photo model & prompt:** owned by `SOSolutions-Server` (`server.js`, `FIREWORKS_PHOTO_MODEL`
  and `FIREWORKS_PHOTO_PROMPT`), which also applies the `"AI photo description:"` disclaimer
  server-side; the app sends only the base64 image. Keep the README's tech table in step when
  the server model changes.

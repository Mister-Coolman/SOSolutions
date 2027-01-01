# SOSolutions

SOSolutions is an iOS app that helps deaf and hard-of-hearing users communicate with emergency dispatchers through a text interface. It transcribes the other person's speech in real time and speaks the user's typed replies into the same phone call.

The person receiving the call uses a regular phone. SOSolutions handles the conversion between speech and text, with additional tools for simplifying instructions and describing the user's surroundings.

## Features

- **Live call transcription:** Follow the conversation through live text updates and chat bubbles.
- **Typed replies spoken aloud:** Type a message and have it read to the person on the other end of the call. Replies are queued so playback does not overlap.
- **Tap to simplify:** Tap an incoming message to rewrite it in simpler language using an on-device language model. Tap again to return to the original wording.
- **Photo-assisted communication:** Take a photo to generate three suggested descriptions. Choose a suggestion to place it in the message field, edit it, and send it. These descriptions are labeled as AI-generated.
- **Location and callback information:** The call introduction can include the caller's location. A saved callback number can be included in the closing message.
- **Medical profile:** Save addresses, medications, allergies, illnesses, and basic personal information locally on the device.
- **Number selection:** Call a configured number, enter a custom number, or choose someone from Contacts.

## How it works

1. The user selects a number and confirms the call.
2. The app connects to the server and joins a Twilio conference. The server dials the recipient into the same conference.
3. The recipient's speech is streamed to Deepgram. Transcripts are sent back to the app over a WebSocket.
4. The user types a reply. ElevenLabs generates speech, which the server plays to the recipient without interrupting the transcription stream.
5. During the conversation, the user can simplify incoming messages or use a photo to help compose a reply.
6. When the user ends the call, the server plays a closing message before disconnecting.

```mermaid
flowchart LR
    App[SwiftUI iOS app] <-->|Call connection| Twilio[Twilio conference]
    Twilio <-->|Phone call| Recipient[Call recipient]
    App <-->|Requests and live updates| Server[Node.js server]
    Twilio -->|Recipient audio| Server
    Server <-->|Speech to text| Deepgram[Deepgram]
    Server <-->|Text to speech| ElevenLabs[ElevenLabs]
    Server -->|Spoken replies| Twilio
    App -->|Photo| Server
    Server <-->|Image descriptions| Fireworks[Fireworks AI]
    App <-->|On-device text simplification| MLX[MLX / Qwen]
```

The backend lives in [SOSolutions-Server](https://github.com/Mister-Coolman/SOSolutions-Server). Its README documents the call lifecycle, playback queue, API routes, and deployment setup.

## Tech stack

| Component | Technology |
| --- | --- |
| iOS interface | Swift and SwiftUI |
| Voice calling | Twilio Voice iOS SDK |
| Text simplification & profile autofill | MLX Swift with fine-tuned Qwen 3 1.7B 4-bit (`Mister-Coolman/sosolutions-qwen3-1.7b-4bit`) |
| Photo descriptions | `deepseek-v4p1-flash` through Fireworks AI (configured server-side in `SOSolutions-Server`) |
| Location | Core Location |
| Contact selection | ContactsUI |
| Medical profile storage | Local JSON file |
| Backend | Node.js, Express, and WebSockets |
| Transcription | Deepgram |
| Speech synthesis | ElevenLabs |
| Backend hosting | Railway |

## Getting started

### Requirements

- Xcode with the iOS 26.2 SDK or later. The project's current deployment target is iOS 26.2.
- An iPhone running a compatible iOS version for camera and calling use.
- An Apple development team configured for device signing.
- A running [SOSolutions server](https://github.com/Mister-Coolman/SOSolutions-Server), with its required service credentials configured.
- Internet access for calling, transcription, photo descriptions, and the initial language-model download.

### Set up the app

1. Clone the repository and open the Xcode project:

   ```sh
   git clone https://github.com/Mister-Coolman/SOSolutions.git
   cd SOSolutions
   open SOSolutions.xcodeproj
   ```

2. Allow Xcode to resolve the Swift Package Manager dependencies.

3. The project reads its configuration from three gitignored files in `SOSolutions/Configs/`. `Debug.xcconfig` (Debug) and `Config.xcconfig` (Release) each contain only `#include "Secrets.xcconfig"`, and `Secrets.xcconfig` holds the values. Copy the templates from `ConfigExamples/`:

   ```sh
   mkdir -p SOSolutions/Configs
   cp ConfigExamples/Config.xcconfig SOSolutions/Configs/Config.xcconfig
   cp ConfigExamples/Config.xcconfig SOSolutions/Configs/Debug.xcconfig
   cp ConfigExamples/Secrets.xcconfig SOSolutions/Configs/Secrets.xcconfig
   ```

   Then fill in `Secrets.xcconfig`:

   ```xcconfig
   SERVER_BASE_URL = https:/$()/your-server.up.railway.app
   APP_API_KEY = same-value-as-server-APP_API_KEY
   PHONE_NUMBERS = +15555550100,+15555550101
   ```

   | Key | Purpose |
   | --- | --- |
   | `SERVER_BASE_URL` | Base URL of the [SOSolutions server](https://github.com/Mister-Coolman/SOSolutions-Server), no trailing slash. All API, WebSocket, and photo-description requests use it. |
   | `APP_API_KEY` | Must match `APP_API_KEY` on the server. Sent as the `X-App-Key` header on every server request and the WebSocket. The server rejects requests without it. |
   | `PHONE_NUMBERS` | Comma-separated preset call destinations. Users can also enter a number or select a contact in the app. |

   `//` starts a comment in `.xcconfig` files, so write URLs as `https:/$()/host`.

4. Under **Signing & Capabilities**, select your development team (a free personal team works) and, if Xcode says the bundle identifier is taken, change it to something unique such as `com.<yourname>.sosolutions` (don't commit the team or bundle identifier changes in `project.pbxproj`). Choose your device, and build and run. With a free team, the app must be reinstalled from Xcode every 7 days.

5. Grant the permissions needed for the features you use, including microphone, camera, and location access. The on-device model downloads when first loaded; the app displays its download status.

### App Attest

The app has code for [App Attest](https://developer.apple.com/documentation/devicecheck/establishing-your-app-s-integrity), which proves to the server that requests come from a genuine copy of the app: `AppAttestManager` attests a device key once per install, then gets a 4-hour bearer token that `SecretsHelper.serverRequest(url:)` attaches to every server request.

**It is switched off in Debug builds** (what Xcode's Run uses), so a free personal team can run the app on a device: personal teams can't sign an app with the App Attest capability. `SOSolutionsDebug.entitlements` therefore has no App Attest key. Attestation then fails at runtime, `AppAttestManager` logs `App Attest failed (retrying in 900 s): …` once and skips it for 15 minutes, and requests carry only `X-App-Key`. The server you point the app at must not set `REQUIRE_APP_ATTEST=true` (use your own server instance if a shared one requires it).

**Release builds keep it** (`SOSolutions.entitlements`, environment `production`). Archiving for TestFlight or the App Store needs a paid Apple Developer Program team anyway; with a free team, build and run Debug only.

To turn it on in Debug once you have a paid team:

1. Add the key back to `SOSolutionsDebug.entitlements` (Xcode: **Signing & Capabilities** → **+ Capability** → **App Attest**), environment `development`.
2. Set up the server side as described in the [server README](https://github.com/Mister-Coolman/SOSolutions-Server#app-attest). Debug builds attest in the development environment, which the server accepts only with `APP_ATTEST_ALLOW_DEVELOPMENT=true`.
3. Only then consider `REQUIRE_APP_ATTEST=true`. Simulators never support App Attest and stop working when it is required.

## Project structure

```text
SOSolutions/
├── SOSolutionsApp.swift           App entry point
├── Root/rootView.swift           Switches between the home and call screens
├── AppView/
│   ├── mainView.swift            Number selection and call confirmation
│   ├── MedicalHistoryView.swift  Medical profile editing and local storage
│   └── ContactPickerView.swift   System contact picker
├── Chat/
│   ├── ChatViewTest.swift        Active call and messaging interface
│   ├── VoIPView.swift            Twilio connection and server communication
│   └── LocationManager.swift     Location lookup and address conversion
├── Camera Testing/
│   ├── CameraPicker.swift        Camera interface
│   └── FireworksService.swift    Photo description requests
├── LLMEvaluator.swift            On-device text simplification
└── SecretsHelper.swift           Number formatting and configuration helpers
```

Despite its filename, `ChatViewTest.swift` is the call screen used by the app's current entry point.

## Data flow

Medical profiles are saved locally as `medicalProfile.json`. Text simplification runs on the device after the model has downloaded. Calling and speech conversion use the backend and its voice services; photos submitted for descriptions are sent through the backend to Fireworks AI. The saved medical profile's callback number is used by the call flow, while the rest of the profile is stored for the user.

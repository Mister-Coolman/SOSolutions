---
name: call-server-endpoint
description: Add or change an HTTP call from the app to SOSolutions-Server (new route, new body field, new response handling). Use for anything that touches serverRequest/postToServer.
---

# Call a server endpoint from the app

Patterns to copy, in `SOSolutions/Chat/VoIPView.swift`: `startPSTNLegIfNeeded()` for the
session guard and surfacing failure; `speak(_:sessionId:url:retryOnUnauthorized:completion:)`
for the 401 retry and a `Bool` completion (it has no session guard: add one if the result
changes call state). For a non-call request, `FireworksService` in
`SOSolutions/Camera Testing/FireworksService.swift`.

## Rules

1. **Build the request with `SecretsHelper.serverRequest(url:)`** (or `postToServer`, which
   uses it). It adds `X-App-Key` and the App Attest bearer token. Never build a bare
   `URLRequest` for the server.
2. **Check the HTTP status.** `let status = (response as? HTTPURLResponse)?.statusCode ?? 0`
   and treat anything outside `200...299` as failure. `error == nil` is not success.
3. **Retry once on 401** after `AppAttestManager.shared.invalidateToken()` (token expired);
   never loop.
4. **Hop to the main queue** before touching `@Published` state, and **guard the session**:
   `guard let self, self.currentSessionId == sessionId else { return }` so a late response
   can't change a newer call.
5. **Surface failure to the user** when it matters (an unsent 911 reply must show
   "Not delivered"; a failed dial must end the call with a message). Log with `print`, never
   the phone number or message text.
6. **Endpoint URL** comes from `SecretsHelper.getServerBaseURL()`; add a computed property
   next to `speakEndpoint` etc.

## Contract changes

A new route or field needs the server side first (`Mister-Coolman/SOSolutions-Server`, skill
`add-app-route`). The server must stay backward compatible with the App Store build; the app
change ships after the server deploys. Update both repos' `docs/ARCHITECTURE.md`.

## Verify

Static checks, then on a device: success path, server returns 4xx/5xx (point
`SERVER_BASE_URL` at a stopped server or temporarily return 500), and 401 retry if relevant.

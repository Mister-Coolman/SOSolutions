import SwiftUI
import AVFoundation
import Combine
import TwilioVoice

final class TwilioVoiceManager: NSObject, ObservableObject, CallDelegate, NotificationDelegate {

    // MARK: - Published State
    @Published var callStatus: String = "Idle"
    @Published var isConnected: Bool = false
    @Published var isMuted: Bool = false
    @Published var statusColor: Color = .gray
    /// True once this call is over, whoever ended it. The chat screen waits
    /// for this before closing so the call is never left running behind it.
    @Published private(set) var callEnded: Bool = false
    /// True once the dispatcher has answered; replies can't be heard before that.
    @Published private(set) var dispatcherConnected: Bool = false
    /// The call ended before the dispatcher answered, and not because the user hung up
    /// (couldn't start, couldn't connect, busy, no answer). The screen offers Try again.
    @Published private(set) var callFailed: Bool = false
    /// The /app WebSocket dropped and the server hasn't registered us again yet. The voice
    /// call may still be up, but transcripts and call events don't arrive meanwhile.
    @Published private(set) var isReconnecting: Bool = false
    /// What the server is playing into the call now. Cleared when the socket drops, since
    /// its `stop` could be missed.
    @Published private(set) var nowPlaying: SpokenItem?
    /// Set when the user hung up but the dispatcher may not know (no answer, goodbye not
    /// played or not confirmed). The screen stays open to show it.
    @Published private(set) var endNotice: String?

    struct SpokenItem: Equatable {
        let text: String
        let target: String
    }

    // MARK: - Chat screen callbacks
    // Transcription updates: (text, isFinal)
    var onTranscriptionUpdate: ((String, Bool) -> Void)?
    var onSpeakingStateChange: ((Bool) -> Void)?
    /// A reply the server accepted but Twilio couldn't play to the dispatcher (its text).
    var onReplyFailed: ((String) -> Void)?
    /// Text (a reply or the intro) the server started playing to the dispatcher.
    var onPlaybackStarted: ((String) -> Void)?
    /// Text that finished playing with no error: the dispatcher heard it. A 200 from
    /// /speak only means queued; a reply dropped at hang-up never gets here.
    var onPlaybackFinished: ((String) -> Void)?

    // MARK: - Private state
    private var accessToken: String?
    private var activeCall: Call?
    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var pingTimer: Timer?

    private var reconnectAttempt: Int = 0
    private var callCancelled = false

    private var currentSessionId: String?
    /// Keeps the ended call's sessionId so already-queued final transcripts from
    /// this call can still land after `hangUp()` clears `currentSessionId`.
    private var lastSessionId: String?
    /// The text the server is playing now. The server sends no per-item "finished": an
    /// item played when the next `start` or a `stop` arrives with no `error` for it first.
    private var playingText: String?
    private var pendingPhoneNumber: String?
    private var calleeCallSid: String?
    private var isEnding = false
    private var captionsPaused = false
    private var hangUpTimeout: DispatchWorkItem?
    private var identity: String?

    var introCallerNumber: String = ""
    // The location for the dispatcher's intro. The dispatcher is dialed (and the intro
    // fixed) once it's final or `locationWait` after it was first asked for, whichever is
    // first; `introLocationSent` then says what actually went out.
    private(set) var introLocation: String = ""
    private var introLocationFinal = false
    private var locationRequestedAt: Date?
    private let locationWait: TimeInterval = 5
    private var pstnRequested = false
    private var pstnWaitWork: DispatchWorkItem?
    @Published private(set) var introLocationSent: String?

    // MARK: - Server configuration
    private let serverBase = SecretsHelper.getServerBaseURL()

    private var tokenEndpoint: String { "\(serverBase)/token" }
    private var startSessionEndpoint: String { "\(serverBase)/start-session" }
    private var speakEndpoint: String { "\(serverBase)/speak" }
    private var endCallEndpoint: String { "\(serverBase)/end-call" }

    // MARK: - Token Fetch
    func fetchToken(completion: (() -> Void)? = nil) {
        updateStatus("Preparing call…", color: .orange)
        callCancelled = false
        authorizeThenRequestToken(completion: completion, retryOnUnauthorized: true)
    }

    private func authorizeThenRequestToken(completion: (() -> Void)?, retryOnUnauthorized: Bool) {
        Task {
            await AppAttestManager.shared.authorize()
            guard !callCancelled else { return }
            requestToken(completion: completion, retryOnUnauthorized: retryOnUnauthorized)
        }
    }

    private func requestToken(completion: (() -> Void)?, retryOnUnauthorized: Bool) {

        guard let components = URLComponents(string: tokenEndpoint) else {
            failBeforeCall("Couldn't start the call (setup problem)")
            return
        }

        guard let url = components.url else {
            failBeforeCall("Couldn't start the call (setup problem)")
            return
        }

        URLSession.shared.dataTask(with: SecretsHelper.serverRequest(url: url)) { [weak self] data, response, error in
            guard let self else { return }

            if let error {
                print("token request failed: \(error.localizedDescription)")
                self.failBeforeCall("Couldn't start the call. Check your internet connection.")
                return
            }

            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            // Server may have dropped our App Attest token (restart, lost key): get a new one once.
            if status == 401, retryOnUnauthorized {
                DispatchQueue.main.async {
                    guard !self.callCancelled else { return }
                    AppAttestManager.shared.invalidateToken()
                    self.authorizeThenRequestToken(completion: completion, retryOnUnauthorized: false)
                }
                return
            }

            guard (200...299).contains(status) else {
                print("token request failed: HTTP \(status)")
                self.failBeforeCall("Couldn't start the call (HTTP \(status))")
                return
            }

            guard
                let data,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let token = json["token"] as? String
            else {
                self.failBeforeCall("Couldn't start the call (setup problem)")
                return
            }

            let identity = json["identity"] as? String
            DispatchQueue.main.async {
                guard !self.callCancelled else { return }
                self.accessToken = token
                self.identity = identity
                self.updateStatus("Connecting…", color: .orange)
                completion?()
            }
        }.resume()
    }

    // MARK: - Outbound Call
    // Steps:
    // 1) create sessionId
    // 2) connect app leg via Twilio Voice SDK with sessionId
    // 3) ask server to start PSTN leg into same conference
    func makeCall(to number: String) {
        guard let token = accessToken else {
            failBeforeCall("Couldn't start the call (setup problem)")
            return
        }

        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failBeforeCall("No number to call")
            return
        }

        let sessionId = UUID().uuidString
        currentSessionId = sessionId
        lastSessionId = sessionId
        pendingPhoneNumber = trimmed
        calleeCallSid = nil
        // The location state (introLocation, locationRequestedAt) is per call screen:
        // Try again makes a new manager. Reset it here if this is ever reused to redial.
        pstnRequested = false
        pstnWaitWork?.cancel()
        pstnWaitWork = nil
        introLocationSent = nil
        playingText = nil
        nowPlaying = nil
        endNotice = nil
        isReconnecting = false
        reconnectAttempt = 0
        isEnding = false
        captionsPaused = false
        callEnded = false
        callFailed = false
        dispatcherConnected = false

        connectWebSocket(sessionId: sessionId)

        let connectOptions = ConnectOptions(accessToken: token) { builder in
            builder.params = [
                "sessionId": sessionId
            ]
        }

        updateStatus("Connecting…", color: .orange)
        activeCall = TwilioVoiceSDK.connect(options: connectOptions, delegate: self)
    }

    // The call couldn't start: end it (so the screen offers Close) and show why in red.
    private func failBeforeCall(_ text: String) {
        DispatchQueue.main.async {
            guard !self.callEnded else { return }
            self.hangUp(status: text)
            self.updateStatus(text, color: .red)
        }
    }

    // iOS mutes haptics while the microphone records unless the audio session allows
    // them, and the call screen's vibrations are how deaf users notice events. Twilio
    // configures the session when the call starts; this adds only that one option to it
    // (no category or route change). Called when the call starts ringing and connects.
    private func allowHapticsDuringCall() {
        do {
            try AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
        } catch {
            print("Couldn't allow haptics during the call: \(error.localizedDescription)")
        }
    }

    // MARK: - Hang Up
    // Ends the call immediately. Safe to call more than once.
    /// `failed`: whether the call never reached the dispatcher. Left nil, it's inferred:
    /// not the user's hang-up and the dispatcher hadn't answered.
    func hangUp(status: String = "Call ended", failed: Bool? = nil) {
        callCancelled = true
        hangUpTimeout?.cancel()
        hangUpTimeout = nil
        pstnWaitWork?.cancel() // never dial the dispatcher for a call that's over
        pstnWaitWork = nil
        if !callEnded && (failed ?? (!isEnding && !dispatcherConnected)) {
            callFailed = true
        }
        activeCall?.disconnect()
        activeCall = nil
        currentSessionId = nil
        pendingPhoneNumber = nil
        isConnected = false
        isMuted = false
        dispatcherConnected = false
        playingText = nil // never heard to the end: not confirmed
        nowPlaying = nil
        isReconnecting = false
        captionsPaused = false
        disconnectWebSocket()
        updateStatus(status, color: .gray)
        callEnded = true
    }

    // The end of the user's own hang-up. `reason` is the server's `call-ending` reason;
    // none means the goodbye played.
    private func finishHangUp(reason: String?) {
        guard !callEnded else { return }
        switch reason {
        case "not-answered":
            // The server also sends this when the dispatcher answered and then left.
            endNotice = dispatcherConnected
                ? "Call ended. The dispatcher had already left."
                : "Call ended before the dispatcher answered"
        case "tts-failed":
            endNotice = "Call ended. We couldn't tell the dispatcher you hung up."
        case "fallback-timeout":
            endNotice = "Call ended. We can't confirm the dispatcher heard the goodbye."
        default:
            break
        }
        hangUp(status: endNotice ?? "Call ended", failed: false)
    }

    private func finishPlaying() {
        guard let text = playingText else { return }
        playingText = nil
        onPlaybackFinished?(text)
    }

    // MARK: - Graceful Hang Up
    // Asks the server to play a goodbye TTS to the dispatcher (with callback
    // number) before disconnecting. Waits for the 'call-ending' WS message,
    // then calls hangUp(). Falls back to immediate hangUp on failure or timeout.
    func gracefulHangUp() {
        guard !callEnded else { return }
        guard let sessionId = currentSessionId,
              activeCall != nil,
              let url = URL(string: endCallEndpoint) else {
            isEnding = true // the user's own hang-up, not a failed call
            hangUp()
            return
        }

        isEnding = true
        // Still waiting for the location: the dispatcher was never dialed, so don't.
        pstnWaitWork?.cancel()
        pstnWaitWork = nil
        updateStatus("Ending call…", color: .orange)

        postToServer(url, body: [
            "sessionId": sessionId
        ]) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error != nil || !(200...299).contains(status) {
                print("end-call request failed: \(error?.localizedDescription ?? "HTTP \(status)")")
                DispatchQueue.main.async {
                    guard let self, self.currentSessionId == sessionId else { return }
                    // No goodbye: the server answers 500 when it couldn't play it (this can
                    // arrive before its 'call-ending'), and if the request itself failed,
                    // hanging up now ends the conference before one could play.
                    self.finishHangUp(reason: "tts-failed")
                }
            }
            // On success, wait for the 'call-ending' WS message
        }

        // Safety net: hang up after 45s even if the WS message never arrives.
        // Tied to this session so it can never end a later call. Usually fires before the
        // server's own 'fallback-timeout' (45 s or more, counted from the goodbye's start).
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.currentSessionId == sessionId else { return }
            print("Graceful hangup timeout — disconnecting")
            self.finishHangUp(reason: "fallback-timeout")
        }
        hangUpTimeout?.cancel()
        hangUpTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: timeout)
    }

    // MARK: - Mute
    func toggleMute() {
        guard let call = activeCall else { return }
        isMuted.toggle()
        call.isMuted = isMuted
    }

    // MARK: - Speak text into the call
    // Calls completion on the main queue with whether the server accepted the text.
    func speak(_ text: String, completion: ((Bool) -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !isEnding,
              let sessionId = currentSessionId,
              let url = URL(string: speakEndpoint) else {
            DispatchQueue.main.async { completion?(false) }
            return
        }
        speak(trimmed, sessionId: sessionId, url: url, retryOnUnauthorized: true, completion: completion)
    }

    private func speak(_ text: String, sessionId: String, url: URL, retryOnUnauthorized: Bool,
                       completion: ((Bool) -> Void)?) {
        postToServer(url, body: [
            "sessionId": sessionId,
            "text": text,
            "target": "callee"
        ]) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                if status == 401, retryOnUnauthorized {
                    guard self.currentSessionId == sessionId, !self.isEnding, !self.callEnded else {
                        completion?(false)
                        return
                    }
                    AppAttestManager.shared.invalidateToken()
                    self.speak(text, sessionId: sessionId, url: url, retryOnUnauthorized: false,
                               completion: completion)
                    return
                }
                guard self.currentSessionId == sessionId || self.currentSessionId == nil else { return }
                let ok = error == nil && (200...299).contains(status)
                if !ok {
                    print("Speak failed: \(error?.localizedDescription ?? "HTTP \(status)")")
                }
                completion?(ok)
            }
        }
    }

    // MARK: - Start PSTN leg after app leg connects
    /// The location is being looked up: the dispatcher isn't dialed until it's final or
    /// `locationWait` has passed (an intro without a location can't be fixed later).
    func locationRequested() {
        if locationRequestedAt == nil { locationRequestedAt = Date() }
    }

    /// A location for the intro. `final: false` is a provisional one (coordinates before
    /// the address is known), used only if the wait runs out first.
    func setIntroLocation(_ text: String, final: Bool) {
        guard !introLocationFinal else { return }
        introLocation = text
        introLocationFinal = final
        if final, pstnWaitWork != nil {
            pstnWaitWork?.cancel()
            pstnWaitWork = nil
            startPSTNLegIfNeeded()
        }
    }

    private func startPSTNLegWhenLocationReady() {
        guard !pstnRequested, pstnWaitWork == nil else { return }
        let remaining = locationRequestedAt.map { locationWait - Date().timeIntervalSince($0) } ?? 0
        if introLocationFinal || remaining <= 0 {
            startPSTNLegIfNeeded()
            return
        }
        let sessionId = currentSessionId
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentSessionId == sessionId, !self.callEnded else { return }
            self.pstnWaitWork = nil
            self.startPSTNLegIfNeeded()
        }
        pstnWaitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    private func startPSTNLegIfNeeded() {
        guard !pstnRequested, !callEnded, !isEnding else { return }
        guard let sessionId = currentSessionId,
              let phoneNumber = pendingPhoneNumber,
              let url = URL(string: startSessionEndpoint) else {
            return
        }

        pstnRequested = true
        introLocationSent = introLocation
        postToServer(url, body: [
            "sessionId": sessionId,
            "to": phoneNumber,
            "callerNumber": introCallerNumber,
            "location": introLocation
        ]) { [weak self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error != nil || !(200...299).contains(status) {
                print("start-session failed: \(error?.localizedDescription ?? "HTTP \(status)")")
                // Don't leave the app leg sitting alone in the conference with the mic open.
                DispatchQueue.main.async {
                    guard let self, self.currentSessionId == sessionId else { return }
                    self.hangUp(status: "Couldn't place call")
                    self.updateStatus("Couldn't place call", color: .red)
                }
                return
            }

            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self, self.currentSessionId == sessionId else { return }
                self.calleeCallSid = json?["calleeCallSid"] as? String
                if !self.dispatcherConnected {
                    self.updateStatus("Calling…", color: .orange)
                }
            }
        }
    }

    // MARK: - WebSocket
    // Server contract is now /app?sessionId=...
    private func connectWebSocket(sessionId: String) {
        guard var components = URLComponents(string: serverBase) else { return }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path += "/app"
        components.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionId)
        ]

        guard let url = components.url else { return }

        disconnectWebSocket()
        let session = URLSession(configuration: .default)
        let socket = session.webSocketTask(with: SecretsHelper.serverRequest(url: url))
        urlSession = session
        webSocket = socket
        socket.resume()
        startPingTimer(sessionId: sessionId, socket: socket)

        let registerMsg = try? JSONSerialization.data(withJSONObject: [
            "type": "register",
            "sessionId": sessionId
        ])

        if let data = registerMsg {
            socket.send(.data(data)) { [weak self] error in
                guard error == nil else { return }
                DispatchQueue.main.async {
                    guard let self,
                          self.currentSessionId == sessionId,
                          self.webSocket === socket else { return }
                    self.reconnectAttempt = 0
                }
            }
        }

        listenWebSocket(sessionId: sessionId, socket: socket)
    }

    private func listenWebSocket(sessionId: String, socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            guard let self else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleWebSocketMessage(text, sessionId: sessionId)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleWebSocketMessage(text, sessionId: sessionId)
                    }
                @unknown default:
                    break
                }
                self.listenWebSocket(sessionId: sessionId, socket: socket)

            case .failure(let error):
                print("WebSocket error: \(error.localizedDescription)")
                DispatchQueue.main.async { [weak self] in
                    self?.socketDropped(socket, retryNow: false)
                }
            }
        }
    }

    // Reconnects after `socket` failed. Ignored unless it's still the current one: a socket
    // we closed or already replaced also reports a failure, and must not start a second one.
    private func socketDropped(_ socket: URLSessionWebSocketTask, retryNow: Bool) {
        guard socket === webSocket, let sessionId = currentSessionId else { return }
        disconnectWebSocket()
        isReconnecting = true
        // Events in the gap (an item's error) are lost: never confirm what was playing.
        playingText = nil
        nowPlaying = nil

        if retryNow {
            connectWebSocket(sessionId: sessionId)
            return
        }
        reconnectAttempt = min(reconnectAttempt + 1, 4)
        let delay = pow(2.0, Double(reconnectAttempt))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.webSocket == nil, self.currentSessionId == sessionId else { return }
            self.connectWebSocket(sessionId: sessionId)
        }
    }

    private func handleWebSocketMessage(_ text: String, sessionId: String) {
        guard
            let data = text.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = json["type"] as? String
        else { return }

        if let msgSessionId = json["sessionId"] as? String, msgSessionId != sessionId {
            return
        }

        switch type {
        case "transcription":
            let transcript = json["transcript"] as? String ?? ""
            let isFinal = json["isFinal"] as? Bool ?? false

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentSessionId == sessionId || (self.currentSessionId == nil && self.lastSessionId == sessionId)
                else { return }
                // Only the dispatcher's line is transcribed, and only after they
                // pick up, so hearing them means they've answered — even if every
                // answer/join event was missed.
                if !transcript.isEmpty, !self.callEnded {
                    if !self.dispatcherConnected {
                        self.dispatcherConnected = true
                        self.captionsPaused = false
                        if !self.isEnding {
                            self.updateStatus("Connected to dispatcher", color: .green)
                        }
                    } else if self.captionsPaused {
                        self.captionsPaused = false
                        if !self.isEnding {
                            self.updateStatus("Connected to dispatcher", color: .green)
                        }
                    }
                }
                self.onTranscriptionUpdate?(transcript, isFinal)
            }

        case "speaking":
            guard let state = json["state"] as? String else { return }
            let isSpeaking = (state == "start" || state == "queued")
            // Twilio couldn't play an accepted reply (server sends its text).
            let failedText = (state == "error" && json["reason"] as? String == "announcement-failed")
                ? json["text"] as? String : nil
            let text = json["text"] as? String
            let target = json["target"] as? String ?? "callee"
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentSessionId == sessionId, !self.callEnded else { return }
                switch state {
                case "start":
                    self.finishPlaying()
                    self.nowPlaying = SpokenItem(text: text ?? "", target: target)
                    if let text, !text.isEmpty {
                        self.playingText = text
                        self.onPlaybackStarted?(text)
                    }
                case "stop":
                    self.finishPlaying()
                    self.nowPlaying = nil
                case "error":
                    // The playing item failed, or (an older server, no text) maybe it did:
                    // either way it must not be confirmed. Another item's error (dropped
                    // from the queue before it started) leaves the playing one alone, unless
                    // it has the same text: then neither is confirmed (the safe side).
                    if text == nil || text == self.playingText { self.playingText = nil }
                    if text == nil || text == self.nowPlaying?.text { self.nowPlaying = nil }
                default:
                    break
                }
                self.onSpeakingStateChange?(isSpeaking)
                if let failedText, !failedText.isEmpty {
                    self.onReplyFailed?(failedText)
                }
            }

        // Twilio CallStatus values for the dispatcher's leg.
        case "call-status":
            guard let status = json["status"] as? String else { return }
            let callSid = json["callSid"] as? String
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentSessionId == sessionId, !self.callEnded else { return }
                // Only the dispatcher leg matters here; ignore anything else once we know its SID.
                if let callee = self.calleeCallSid, let callSid, callSid != callee { return }
                switch status {
                case "ringing":
                    // Twilio callbacks can arrive late: don't undo "Connected".
                    if !self.dispatcherConnected {
                        self.updateStatus("Ringing…", color: .orange)
                    }
                case "in-progress":
                    self.dispatcherConnected = true
                    if !self.captionsPaused && !self.isEnding {
                        self.updateStatus("Connected to dispatcher", color: .green)
                    }
                case "completed":
                    // Twilio reports an unanswered call as busy/no-answer, so "completed"
                    // means it was answered even if we missed every answer signal.
                    self.hangUp(status: self.isEnding ? "Call ended" : "Dispatcher hung up", failed: false)
                case "busy":
                    self.hangUp(status: "Line busy")
                case "no-answer":
                    self.hangUp(status: "No answer")
                case "failed", "canceled":
                    self.hangUp(status: "Call failed")
                default:
                    break
                }
            }

        // Twilio conference StatusCallbackEvent values.
        case "conference":
            guard let event = json["event"] as? String else { return }
            let participantLabel = json["participantLabel"] as? String
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentSessionId == sessionId, !self.callEnded else { return }
                // Not answered yet: don't show green (or overwrite "Connected") here.
                if event == "conference-start", !self.dispatcherConnected {
                    self.updateStatus("Calling…", color: .orange)
                }
                // Backup signal that the dispatcher answered, in case the call-status message was missed.
                if event == "participant-join",
                   participantLabel?.hasPrefix("callee-") == true,
                   !self.dispatcherConnected {
                    self.dispatcherConnected = true
                    if !self.captionsPaused && !self.isEnding {
                        self.updateStatus("Connected to dispatcher", color: .green)
                    }
                }
            }

        case "server":
            guard let event = json["event"] as? String else { return }
            let calleeJoined = json["calleeJoined"] as? Bool ?? false
            let calleeSid = json["calleeCallSid"] as? String
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentSessionId == sessionId, !self.callEnded else { return }
                switch event {
                case "registered":
                    self.isReconnecting = false
                    if self.calleeCallSid == nil, let calleeSid {
                        self.calleeCallSid = calleeSid
                    }
                    // Clear paused state on reconnect; the server sends `captions-status: paused`
                    // right after `registered` if captions are still paused.
                    let wasCaptionsPaused = self.captionsPaused
                    self.captionsPaused = false
                    // On a reconnect, pick up an answer we missed while the socket was down.
                    if calleeJoined && !self.dispatcherConnected {
                        self.dispatcherConnected = true
                        if !self.isEnding {
                            self.updateStatus("Connected to dispatcher", color: .green)
                        }
                    } else if wasCaptionsPaused, !self.isEnding {
                        if self.dispatcherConnected {
                            self.updateStatus("Connected to dispatcher", color: .green)
                        } else if self.isConnected {
                            self.updateStatus("Calling…", color: .orange)
                        } else {
                            self.updateStatus("Connecting…", color: .orange)
                        }
                    } else if !self.isConnected, !self.isEnding {
                        // Don't overwrite a live call's status when the socket merely reconnects.
                        self.updateStatus("Connecting…", color: .orange)
                    }
                case "app-ws-connected", "stream-started":
                    break
                default:
                    break
                }
            }

        case "captions-status":
            guard let status = json["status"] as? String else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentSessionId == sessionId, !self.callEnded, !self.isEnding else { return }
                switch status {
                case "paused":
                    self.captionsPaused = true
                    self.updateStatus("Captions paused", color: .orange)
                case "active":
                    self.captionsPaused = false
                    if self.dispatcherConnected {
                        self.updateStatus("Connected to dispatcher", color: .green)
                    } else if self.isConnected {
                        self.updateStatus("Calling…", color: .orange)
                    }
                default:
                    break
                }
            }

        case "call-ending":
            // The goodbye played, or (with a reason) couldn't: disconnect now.
            let reason = json["reason"] as? String
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentSessionId == sessionId, !self.callEnded else { return }
                self.finishHangUp(reason: reason)
            }

        default:
            break
        }
    }

    private func startPingTimer(sessionId: String, socket: URLSessionWebSocketTask) {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self,
                  self.webSocket === socket,
                  self.currentSessionId == sessionId else { return }
            socket.sendPing { [weak self] error in
                guard let error else { return }
                print("WebSocket ping failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.socketDropped(socket, retryNow: true)
                }
            }
        }
        if let pingTimer {
            RunLoop.main.add(pingTimer, forMode: .common)
        }
    }

    private func stopPingTimer() {
        pingTimer?.invalidate()
        pingTimer = nil
    }

    private func disconnectWebSocket() {
        stopPingTimer()
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    // MARK: - CallDelegate
    func callDidStartRinging(call: Call) {
        allowHapticsDuringCall()
        let sessionId = currentSessionId
        DispatchQueue.main.async { [weak self] in
            guard let self, let sessionId,
                  self.currentSessionId == sessionId,
                  !self.callEnded, !self.dispatcherConnected else { return }
            self.updateStatus("Connecting…", color: .orange)
        }
    }

    func callDidConnect(call: Call) {
        print("APP CALL CONNECTED, sid:", call.sid)
        guard !callEnded else {
            call.disconnect()
            return
        }
        activeCall = call
        allowHapticsDuringCall()
        isConnected = true
        reconnectAttempt = 0
        // Guarded in case it ever runs after the dispatcher answered.
        if !dispatcherConnected {
            updateStatus("Calling…", color: .orange)
        }
        startPSTNLegWhenLocationReady()
    }

    func callDidDisconnect(call: Call, error: Error?) {
        print("APP CALL DISCONNECTED, sid:", call.sid, "error:", error?.localizedDescription ?? "none")
        // hangUp() already set the final status if we ended the call ourselves.
        guard !callEnded else { return }
        // Our connection dropped while hanging up: the goodbye may not have been heard.
        if error != nil, isEnding {
            let notice = "Call dropped. We can't confirm the dispatcher heard the goodbye."
            endNotice = notice
            hangUp(status: notice)
            return
        }
        // We didn't end it, so the conference ended because the dispatcher left.
        hangUp(status: error != nil ? "Call dropped" : "Dispatcher hung up")
    }

    func callDidFailToConnect(call: Call, error: Error) {
        // Twilio Voice error code (e.g. 20101 invalid token, 31005 server hung up,
        // 31208 microphone denied): shown so failures can be diagnosed on a device.
        let code = (error as NSError).code
        print("APP CALL FAILED TO CONNECT, sid:", call.sid, "code:", code, "error:", error.localizedDescription)
        guard !callEnded else { return }
        hangUp(status: "Failed to connect (\(code))")
        updateStatus("Failed to connect (\(code))", color: .red)
    }

    // MARK: - NotificationDelegate
    func callInviteReceived(callInvite: CallInvite) {}
    func cancelledCallInviteReceived(cancelledCallInvite: CancelledCallInvite, error: Error) {}

    // MARK: - Helpers
    // POSTs JSON to the server after making sure the App Attest token is fresh.
    private func postToServer(_ url: URL, body: [String: Any],
                              completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        Task {
            await AppAttestManager.shared.authorize()
            var request = SecretsHelper.serverRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            URLSession.shared.dataTask(with: request, completionHandler: completion).resume()
        }
    }

    private func updateStatus(_ text: String, color: Color) {
        DispatchQueue.main.async { [weak self] in
            self?.callStatus = text
            self?.statusColor = color
        }
    }
}

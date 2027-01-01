import PhotosUI
import SwiftUI
import UIKit

struct Message: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var simpleText: String? = nil
    let isUser: Bool
    var showSimple: Bool = false
    /// Typed reply the dispatcher never heard: the server rejected it, or accepted it
    /// but Twilio couldn't play it.
    var sendFailed: Bool = false
}

struct ChatViewTest: View {
    @Binding var inChat: Bool
    @Binding var callNumber: String
    /// Text typed during a failed attempt, put back in the message box on Try again.
    var initialDraft: String = ""
    /// "Try again" after a failed call, with the current draft: the parent gives this
    /// screen a new identity.
    var onRetry: (String) -> Void = { _ in }

    @Environment(\.dynamicTypeSize) private var typeSize

    @StateObject private var voiceManager = TwilioVoiceManager()
    @StateObject private var locationManager = LocationManager()
    @State private var currentFix: LocationFix?
    @State private var locationLookup: LocationLookup = .finding
    @State private var isRefreshingLocation = false
    // A location that arrived after the dispatcher was dialed (so not in the intro):
    // sent as a message once they answer.
    @State private var lateLocation: LocationFix?
    // What the dispatcher was last told, shown so the user can correct it. Set only once
    // a location message (or the intro carrying it) finished playing to the dispatcher.
    @State private var locationSentShort: String?
    // Location messages: id -> short form for the bar. Retried once automatically.
    @State private var locationMessageIDs: [UUID: String] = [:]
    @State private var retriedLocationIDs: Set<UUID> = []
    // The server's intro has played (or failed): a late location goes after it, not before.
    @State private var introDone = false
    // The server started playing the intro with the location in it.
    @State private var introStarted = false
    // The intro failed to play: whatever location we get must go as a message.
    @State private var introFailed = false
    // Addresses from the profile. Unlabeled: any could be home, work or someone else's.
    @State private var savedAddresses: [String] = []

    @State private var messages: [Message] = []
    @State private var inputText: String = ""
    // One body line at the current text size (so large text isn't clipped before the
    // first measurement), within the 44...120 the text view allows.
    @State private var composerHeight: CGFloat = min(max(UIFont.preferredFont(forTextStyle: .body).lineHeight + 4, 44), 120)
    // Bumped to open the keyboard in the composer (e.g. after "Use this suggestion").
    // Not @FocusState: `.focused` on the UIKit text view doesn't move first responder.
    @State private var composerFocusRequest = 0
    // Bumped when the UIKit text view starts editing (`.focused` doesn't see that).
    @State private var composerEditingTick = 0
    @State private var isKeyboardVisible = false
    // Bumped when the keyboard finishes showing or changes height while open.
    @State private var keyboardShownTick = 0

    // Camera / image analysis
    @State private var image: UIImage?
    @State private var descriptions: [PhotoDescription] = []
    @State private var addedDescriptionIDs: Set<UUID> = []
    @State private var errorMessage: String?
    @State private var isLoading = false
    @State private var showCamera = false
    @State private var showPhotoLibrary = false
    @State private var cameraImage: UIImage?
    @State private var selectedPhotoItem: PhotosPickerItem?

    // Transcription accumulation
    @State private var currentTranscript: String = ""
    @State private var lastStableTranscript: String = ""
    @State private var lastCommitTime: Date? = nil
    @State private var silenceTimer: Timer?

    // Speaking state from VoIP manager
    @State private var isRemoteSpeaking = false
    @State private var hasStartedCall = false
    @State private var isEndingCall = false
    @State private var confirmHangUp = false
    // Bumped for each new dispatcher bubble (or new words in one): drives the haptic.
    @State private var dispatcherSpeechTick = 0

    // Local simplifier & Medical History autofill
    @State private var llm = LLMEvaluator.shared
    @State private var simplifyingMessageID: UUID?
    @State private var profileAutofillSuggestion: String?
    @State private var profileAutofillTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            let availableHeight = geo.size.height
            VStack(spacing: 0) {
                header
                Divider()
                messageList(availableHeight: availableHeight)
                if !descriptions.isEmpty {
                    suggestionsView(maxHeight: suggestionsMaxHeight(for: availableHeight))
                        .padding(.horizontal)
                        .padding(.top, isKeyboardVisible ? 6 : 10)
                } else if let autofill = profileAutofillSuggestion, !voiceManager.callEnded {
                    profileAutofillBar(autofill, maxHeight: autofillMaxHeight(for: availableHeight))
                        .padding(.horizontal)
                        .padding(.top, isKeyboardVisible ? 6 : 10)
                }
                composer
                    .padding(.horizontal)
                    .padding(.top, isKeyboardVisible ? 6 : 10)
                    .padding(.bottom, isKeyboardVisible ? 6 : 10)
                    .background(Color(.systemBackground))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarBackButtonHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(.easeOut(duration: 0.25)) {
                isKeyboardVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.25)) {
                isKeyboardVisible = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            keyboardShownTick += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
            if isKeyboardVisible {
                keyboardShownTick += 1
            }
        }
        .onAppear {
            guard !hasStartedCall else { return }
            hasStartedCall = true
            if inputText.isEmpty { inputText = initialDraft }
            startCall()
            // Preload the on-device model in the background so it's ready
            // before the user taps a message to simplify.
            Task { try? await llm.load() }
        }
        .onDisappear {
            silenceTimer?.invalidate()
            silenceTimer = nil
            profileAutofillTask?.cancel()
            profileAutofillTask = nil
        }
        .onChange(of: voiceManager.callFailed) { _, failed in
            if failed {
                // Not callStatus: it's updated asynchronously and may still say "Ringing…".
                announce("The call didn't connect. Try again is at the end of the conversation.")
            }
        }
        .onChange(of: voiceManager.callEnded) { _, ended in
            // Keep the dispatcher's last words: commit whatever was still a live preview.
            if ended {
                silenceTimer?.invalidate()
                silenceTimer = nil
                commitTranscript(force: true)
            }
            // Close the screen only after the goodbye has played and the call is down. If the
            // dispatcher may not know the user hung up, stay until they've read why.
            if ended && isEndingCall {
                if let notice = voiceManager.endNotice {
                    isEndingCall = false // turns the hang-up button into Close
                    announce(spoken(notice, "Close is at the top of the screen."))
                } else {
                    leaveChat()
                }
            }
        }
        .onChange(of: cameraImage) { _, newImage in
            guard let newImage else { return }
            cameraImage = nil
            image = newImage
            Task { await analyze(newImage) }
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedPhotoItem = nil
            // Set loading immediately so the banner shows and cameraButton disables
            // while the library photo is being transferred and decoded.
            isLoading = true
            errorMessage = nil
            descriptions = []
            addedDescriptionIDs = []
            Task {
                do {
                    if let data = try await newItem.loadTransferable(type: Data.self),
                       let uiImage = UIImage(data: data) {
                        image = uiImage
                        await analyze(uiImage)
                    } else {
                        isLoading = false
                        errorMessage = "Couldn't load the selected photo."
                    }
                } catch {
                    isLoading = false
                    errorMessage = "Couldn't load the selected photo."
                }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(image: $cameraImage)
                .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showPhotoLibrary, selection: $selectedPhotoItem, matching: .images)
        // Vibration is how many deaf users notice things: dispatcher answered, new
        // dispatcher speech, a reply that wasn't delivered, call over.
        .sensoryFeedback(.success, trigger: voiceManager.dispatcherConnected) { old, new in !old && new }
        .onChange(of: voiceManager.dispatcherConnected) { _, connected in
            guard connected else { return }
            // Normally the intro's end (speaking stops) marks it done; this is the fallback.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                // The intro with the location never started: it couldn't be made (an older
                // server doesn't say so). Send the location; a duplicate beats none.
                if let sent = voiceManager.introLocationSent, !sent.isEmpty, !introStarted, !introFailed {
                    introFailed = true
                    if let fix = currentFix { lateLocation = fix }
                }
                introDone = true
                sendLateLocationIfAnswered()
            }
        }
        .onChange(of: isRemoteSpeaking) { old, new in
            guard old, !new, voiceManager.dispatcherConnected else { return }
            introDone = true
            sendLateLocationIfAnswered()
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: dispatcherSpeechTick)
        .sensoryFeedback(.error, trigger: failedReplyCount) { old, new in new > old }
        .sensoryFeedback(.warning, trigger: voiceManager.callEnded) { old, new in !old && new }
        // An alert, not a confirmationDialog: on iOS 26 the dialog is a popover that drops
        // its cancel button, leaving only "Hang up".
        .alert("End the call?", isPresented: $confirmHangUp) {
            Button("Stay on the call", role: .cancel) {}
            Button("End call", role: .destructive) {
                endCall()
            }
        } message: {
            Text("We'll try to tell the dispatcher you hung up.")
        }
    }

    private var failedReplyCount: Int {
        messages.filter { $0.sendFailed }.count
    }

    private var header: some View {
        let maxTypeSize: DynamicTypeSize = isKeyboardVisible ? .xxxLarge : .accessibility2
        return VStack(spacing: isKeyboardVisible ? 6 : 12) {
            // At accessibility text sizes the row is too narrow for the number and status:
            // buttons on one row, call info full width below. Keep a single row while the
            // keyboard is open so the message list keeps room for the newest message.
            if typeSize.isAccessibilitySize && !isKeyboardVisible {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        hangUpButton
                        Spacer()
                        cameraButton
                    }
                    callInfo
                }
            } else {
                HStack(spacing: 12) {
                    hangUpButton
                    callInfo
                    Spacer()
                    cameraButton
                }
            }

            // No banner for the live transcript: its bubble is right below.
            if voiceManager.nowPlaying != nil || isLoading || errorMessage != nil {
                HStack(spacing: 10) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: errorMessage != nil ? "exclamationmark.triangle" : "speaker.wave.2.fill")
                            .foregroundStyle(.secondary)
                    }

                    Text(bannerText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(isKeyboardVisible ? 8 : 12)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(.horizontal)
        .padding(.vertical, isKeyboardVisible ? 8 : 16)
        .background(Color(.systemBackground))
        // Past this size the header would leave almost no room for the conversation.
        .dynamicTypeSize(...maxTypeSize)
    }

    private var hangUpButton: some View {
        Button {
            // Ending a 911 call by accident is hard to undo: confirm first.
            if voiceManager.callEnded {
                endCall()
            } else {
                confirmHangUp = true
            }
        } label: {
            Group {
                if isEndingCall {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: voiceManager.callEnded ? "xmark" : "phone.down.fill")
                        .font(.title3.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // stays inside the circle
                }
            }
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(voiceManager.callEnded ? Color.gray : Color.red)
            .clipShape(Circle())
        }
        .disabled(isEndingCall)
        .accessibilityLabel(voiceManager.callEnded ? "Close" : "Hang up")
    }

    private var callInfo: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(callNumber.isEmpty ? "Voice call" : SecretsHelper.displayFormat(callNumber))
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.6)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(showsReconnecting ? Color.orange : voiceManager.statusColor)
                    .frame(width: 8, height: 8)

                // The most important fact on the screen: never truncate it.
                Text(statusText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: showsReconnecting) { _, reconnecting in
            if reconnecting {
                announce("Reconnecting…")
            } else if callIsLive {
                announce("Connected again.")
            }
        }
        .sensoryFeedback(.warning, trigger: showsReconnecting) { old, new in !old && new }
        .sensoryFeedback(.success, trigger: showsReconnecting) { old, new in old && !new && callIsLive }
    }

    private var callIsLive: Bool {
        voiceManager.isConnected && !voiceManager.callEnded && !isEndingCall
    }

    // Not while hanging up: "Ending call…" matters more then.
    private var showsReconnecting: Bool {
        voiceManager.isReconnecting && callIsLive
    }

    private var cameraButton: some View {
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    showCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }
            Button {
                showPhotoLibrary = true
            } label: {
                Label("Choose from Library", systemImage: "photo.on.rectangle")
            }
        } label: {
            Image(systemName: "camera.fill")
                .font(.title3.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(voiceManager.callEnded ? Color.gray : Color.accentColor)
                .clipShape(Circle())
        }
        .disabled(isLoading || voiceManager.callEnded)
        .accessibilityLabel("Describe a photo")
        .accessibilityHint("Take a photo or choose one from your library to suggest descriptions to send")
    }

    private func messageList(availableHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if messages.isEmpty && currentTranscript.isEmpty && !voiceManager.callEnded {
                        waitingGuidance
                    }

                    ForEach($messages) { $message in
                        messageRow(message: $message)
                    }

                    if !currentTranscript.isEmpty {
                        HStack {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("Live transcript", systemImage: "waveform")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)

                                Text(currentTranscript)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)

                                Text("Listening…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Color.accentColor.opacity(0.07))
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            Spacer(minLength: 40)
                        }
                    }

                    if voiceManager.callFailed {
                        failedCallCard
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("bottomID")
                }
                .padding(.horizontal)
                .padding(.vertical, isKeyboardVisible ? 8 : 16)
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .frame(maxHeight: .infinity)
            .layoutPriority(1)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: messages.last?.text) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: currentTranscript) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: descriptions) { _, newDescriptions in
                scrollToBottom(proxy)
                if !newDescriptions.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        scrollToBottom(proxy)
                    }
                }
            }
            .onChange(of: profileAutofillSuggestion) { _, newSuggestion in
                scrollToBottom(proxy)
                if newSuggestion != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        scrollToBottom(proxy)
                    }
                }
            }
            .onChange(of: voiceManager.callFailed) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: isKeyboardVisible) { _, visible in
                if visible {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: keyboardShownTick) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: typeSize) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: bannerText) { _, newBanner in
                if !newBanner.isEmpty {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: Int(availableHeight)) { oldHeight, newHeight in
                if newHeight < oldHeight {
                    scrollToBottom(proxy)
                }
            }
            // Fallback when keyboard notifications don't fire (e.g. hardware keyboard).
            .onChange(of: composerEditingTick) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    scrollToBottom(proxy)
                }
            }
        }
    }

    // Instead of a blank screen while the call connects.
    private var waitingGuidance: some View {
        VStack(spacing: 12) {
            Text(statusText == "Idle" ? "Preparing call…" : statusText)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("The dispatcher's words will appear here.")
            Text("You can start typing your message now.")
        }
        .font(.body)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal)
        .accessibilityElement(children: .combine)
    }

    // The call never reached the dispatcher: the next step has to be on screen.
    private var failedCallCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Couldn't connect the call", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Button {
                onRetry(inputText)
            } label: {
                Label("Try again", systemImage: "arrow.clockwise")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Self.retryGreen)

            Text("If text-to-911 works where you are, you can also text 911 from Messages.")
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            // The raw reason (e.g. a Twilio code) is for support, not the headline.
            Text("Details: \(voiceManager.callStatus)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func messageRow(message: Binding<Message>) -> some View {
        HStack {
            if message.wrappedValue.isUser {
                Spacer(minLength: 40)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(displayText(for: message.wrappedValue))
                    .foregroundStyle(message.wrappedValue.isUser ? .white : .primary)
                    .textSelection(.enabled)

                if !message.wrappedValue.isUser {
                    Text(simplifyFootnote(for: message.wrappedValue))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if message.wrappedValue.sendFailed {
                    // Retrying needs a live call.
                    Label(voiceManager.callEnded ? "Not delivered" : "Not delivered. Tap to retry.",
                          systemImage: "exclamationmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .padding(12)
            .background(userBubbleColor(for: message.wrappedValue))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture {
                bubbleTapped(message)
            }
            // VoiceOver: say who spoke, and offer the same action as a tap.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(bubbleAccessibilityLabel(message.wrappedValue))
            .accessibilityHint(bubbleAccessibilityHint(message.wrappedValue))
            .accessibilityAddTraits(bubbleIsActionable(message.wrappedValue) ? .isButton : [])
            .accessibilityAction {
                bubbleTapped(message)
            }
            .accessibilityAction(named: "Copy") {
                UIPasteboard.general.string = shownWords(for: message.wrappedValue)
            }

            if !message.wrappedValue.isUser {
                Spacer(minLength: 40)
            }
        }
    }

    // Cap the entire suggestions area so it cannot cover the message list or composer.
    private func suggestionsMaxHeight(for availableHeight: CGFloat) -> CGFloat {
        if isKeyboardVisible {
            return min(120, max(88, availableHeight * 0.24))
        }
        return min(260, max(140, availableHeight * 0.35))
    }

    private func autofillMaxHeight(for availableHeight: CGFloat) -> CGFloat {
        if isKeyboardVisible {
            return min(110, max(84, availableHeight * 0.22))
        }
        return min(200, max(120, availableHeight * 0.28))
    }

    private func suggestionsView(maxHeight: CGFloat) -> some View {
        let maxTypeSize: DynamicTypeSize = isKeyboardVisible ? .accessibility1 : .accessibility2
        let listMaxHeight = max(40, maxHeight - (isKeyboardVisible ? 52 : 76))

        return VStack(alignment: .leading, spacing: isKeyboardVisible ? 4 : 8) {
            HStack(spacing: 8) {
                Label("Tap to add", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: 4)

                Button("Done") {
                    descriptions.removeAll()
                    addedDescriptionIDs.removeAll()
                }
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .buttonStyle(.plain)
                .frame(minHeight: isKeyboardVisible ? 32 : 44)
                .contentShape(Rectangle())
                .accessibilityLabel("Dismiss photo descriptions")
            }

            // All three suggestions shown together in a height-capped scroll view so
            // they stay usable at largest Dynamic Type sizes even with the keyboard open.
            ScrollView {
                VStack(alignment: .leading, spacing: isKeyboardVisible ? 6 : 8) {
                    ForEach(descriptions) { item in
                        let isAdded = addedDescriptionIDs.contains(item.id)
                        Button {
                            appendSuggestion(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(item.focus)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isAdded ? Color.accentColor : .secondary)
                                    Spacer()
                                    Image(systemName: isAdded ? "checkmark.circle.fill" : "plus.circle")
                                        .font(.subheadline)
                                        .foregroundStyle(isAdded ? Color.accentColor : .secondary)
                                        .accessibilityHidden(true)
                                }

                                Text(item.text)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(isKeyboardVisible ? 8 : 10)
                            .background(isAdded ? Color.accentColor.opacity(0.14) : Color.orange.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(item.focus). \(item.text)")
                        .accessibilityValue(isAdded ? "Added" : "")
                        .accessibilityHint("Appends this description to your message")
                    }
                }
            }
            .scrollIndicators(.visible)
            .frame(maxHeight: listMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(isKeyboardVisible ? 8 : 12)
        .frame(maxHeight: maxHeight)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 10, y: 2)
        // Outside the message list's scroll view: capped like header and locationBar so
        // largest Dynamic Type sizes with the keyboard open cannot push Hang up or Send off screen.
        .dynamicTypeSize(...maxTypeSize)
    }

    private static let photoDisclaimerPrefix = "AI photo description:"

    private func appendSuggestion(_ item: PhotoDescription) {
        let existing = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let textToAppend: String
        // Keep the server-supplied disclaimer once at the first photo description;
        // omit the repeated prefix on additional suggestions so the dispatcher doesn't hear it twice.
        if existing.localizedCaseInsensitiveContains(Self.photoDisclaimerPrefix),
           let range = item.text.range(of: Self.photoDisclaimerPrefix, options: [.anchored, .caseInsensitive]) {
            textToAppend = item.text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            textToAppend = item.text
        }
        guard !textToAppend.isEmpty else { return }
        inputText = existing.isEmpty ? textToAppend : "\(existing) \(textToAppend)"
        addedDescriptionIDs.insert(item.id)
        announce("Added to message.")
        // The composer is disabled once the call is over: don't open a keyboard into it.
        if !voiceManager.callEnded { composerFocusRequest += 1 }
    }

    private func profileAutofillBar(_ suggestion: String, maxHeight: CGFloat) -> some View {
        let maxTypeSize: DynamicTypeSize = isKeyboardVisible ? .accessibility1 : .accessibility2
        let textMaxHeight = isKeyboardVisible
            ? max(32, maxHeight - 60)
            : min(80, max(40, maxHeight - 120))

        return VStack(alignment: .leading, spacing: isKeyboardVisible ? 4 : 8) {
            if isKeyboardVisible {
                HStack(spacing: 8) {
                    Button {
                        applyProfileAutofill(suggestion)
                    } label: {
                        Text("Use this")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Use medical profile suggestion")

                    Spacer(minLength: 4)

                    Button {
                        profileAutofillSuggestion = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 36, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss medical profile suggestion")
                }
            } else {
                HStack {
                    Label("From my medical profile", systemImage: "heart.text.square")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    Spacer()

                    Button("Dismiss") {
                        profileAutofillSuggestion = nil
                    }
                    .font(.subheadline)
                    .lineLimit(1)
                    .buttonStyle(.plain)
                }
            }

            // Capped and scrollable so very large Dynamic Type cannot push the
            // header or composer off screen.
            ScrollView {
                Text(suggestion)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                    .padding(isKeyboardVisible ? 8 : 10)
            }
            .frame(maxHeight: textMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.blue.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if !isKeyboardVisible {
                Button {
                    applyProfileAutofill(suggestion)
                } label: {
                    Text("Use this")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .accessibilityLabel("Use medical profile suggestion")
            }
        }
        .padding(isKeyboardVisible ? 8 : 12)
        .frame(maxHeight: maxHeight)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .dynamicTypeSize(...maxTypeSize)
    }

    private func applyProfileAutofill(_ suggestion: String) {
        let existing = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        inputText = existing.isEmpty ? suggestion : "\(existing) \(suggestion)"
        profileAutofillSuggestion = nil
        if !voiceManager.callEnded { composerFocusRequest += 1 }
    }

    private func refreshProfileAutofill(for dispatcherText: String) {
        // Clear any previous suggestion as soon as a new dispatcher message commits so
        // an earlier caller answer cannot linger after the dispatcher switches to a bystander.
        profileAutofillSuggestion = nil
        profileAutofillTask?.cancel()
        profileAutofillTask = nil

        guard !voiceManager.callEnded else { return }
        guard let profile = MedicalProfile.loadSaved(), profile.hasAnyAutofillData else { return }

        profileAutofillTask = Task {
            guard let intent = await llm.classifyMedicalAutofill(dispatcherMessage: dispatcherText),
                  !Task.isCancelled,
                  intent.aboutCaller else {
                return
            }
            // Addresses are handled by `locationBar` (GPS + unlabeled saved addresses),
            // so never auto-suggest a saved home/work address for an emergency location question.
            let nonAddressFields = intent.fields.filter { $0 != .address }
            guard !nonAddressFields.isEmpty,
                  let reply = profile.autofillReply(for: nonAddressFields) else {
                return
            }
            if !voiceManager.callEnded {
                profileAutofillSuggestion = reply
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !voiceManager.callEnded {
                locationBar
            }
            if let composerNote {
                Text(composerNote)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
            composerRow
        }
    }

    // Why the user can't send right now, if they can't.
    private var composerNote: String? {
        if voiceManager.callFailed { return "The call didn't connect." }
        if voiceManager.callEnded { return "The call has ended." }
        if isEndingCall { return "Ending the call…" }
        if !voiceManager.isConnected || !voiceManager.dispatcherConnected {
            return "You can send messages once the dispatcher answers. You can type now."
        }
        return nil
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 10) {
            GrowingTextView(text: $inputText, measuredHeight: $composerHeight,
                            focusRequest: composerFocusRequest) {
                composerEditingTick += 1
            }
                .frame(height: composerHeight)
                .overlay(alignment: .topLeading) {
                    if inputText.isEmpty {
                        Text("Message to dispatcher")
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .disabled(voiceManager.callEnded)

            Button {
                sendMessage()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.body.weight(.bold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(canSend ? Color.accentColor : Color.gray.opacity(0.35))
                    .clipShape(Circle())
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
    }

    // Replies only reach the dispatcher once they've answered, and anything sent
    // during the goodbye would be cut off when the call ends.
    private var canDeliver: Bool {
        voiceManager.isConnected && voiceManager.dispatcherConnected && !isEndingCall
    }

    private var canSend: Bool {
        canDeliver && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var statusText: String {
        if voiceManager.callFailed {
            return "Call didn't connect"
        }
        // Over callStatus, not in it: call events that arrive on the way back still update it.
        if showsReconnecting {
            return "Reconnecting…"
        }
        // Not replaced by "Speaking": the connection state is what the user checks at a
        // glance. What's playing goes in the banner.
        return voiceManager.callStatus
    }

    private var bannerText: String {
        if let errorMessage, !errorMessage.isEmpty {
            return errorMessage
        }
        if isLoading {
            return "Analyzing photo…"
        }
        if let item = voiceManager.nowPlaying {
            return speakingText(for: item)
        }
        return ""
    }

    // The server doesn't label what it plays, so it's told apart by its text: a reply is one
    // of the user's messages, and the intro and goodbye start with the server's fixed wording
    // (playIntroMessage and /end-call in server.js). Anything else gets the general text.
    private func speakingText(for item: TwilioVoiceManager.SpokenItem) -> String {
        guard item.target == "callee" else {
            return "The app is speaking on the call…"
        }
        if messages.contains(where: { $0.isUser && $0.text == item.text }) {
            return "Reading your message to the dispatcher…"
        }
        if item.text.hasPrefix("This call is from a hearing-impaired person") {
            return isIntroWithLocation(item.text)
                ? "Telling the dispatcher who you are and where you are…"
                : "Telling the dispatcher about your call…"
        }
        if item.text.hasPrefix("The caller is ending the call") {
            return "Telling the dispatcher you're hanging up…"
        }
        return "The app is speaking to the dispatcher… You can keep typing."
    }

    // Dark green: white text on system green is about 2:1.
    private static let retryGreen = Color(red: 0.10, green: 0.50, blue: 0.20)

    // Dark red: white text on it stays readable (system red is too light for small text).
    private static let failedBubbleColor = Color(red: 0.70, green: 0.11, blue: 0.11)

    private func userBubbleColor(for message: Message) -> Color {
        // Grouped variant: plain secondarySystemBackground is the same grey as the
        // screen in light mode, which made dispatcher bubbles invisible.
        guard message.isUser else { return Color(.secondarySystemGroupedBackground) }
        return message.sendFailed ? Self.failedBubbleColor : Color.accentColor
    }

    private func bubbleIsActionable(_ message: Message) -> Bool {
        !message.isUser || (message.sendFailed && !voiceManager.callEnded)
    }

    private func bubbleTapped(_ message: Binding<Message>) {
        if message.wrappedValue.isUser {
            if message.wrappedValue.sendFailed {
                deliver(messageID: message.wrappedValue.id)
            }
        } else {
            handleMessageTap(message)
        }
    }

    private func bubbleAccessibilityLabel(_ message: Message) -> String {
        if message.isUser {
            return spoken("You: \(message.text)", message.sendFailed ? "Not delivered." : nil)
        }
        if message.simpleText == Self.simplifyingText {
            return spoken("Dispatcher: \(message.text)", "Simplifying.")
        }
        if message.simpleText == Self.simplifyFailedText {
            return spoken("Dispatcher: \(message.text)", "Couldn't simplify.")
        }
        let shown = shownWords(for: message)
        return spoken("Dispatcher: \(shown)", shown != message.text ? "Simplified." : nil)
    }

    // "text" + "suffix" as sentences, without "?." or "..": end the text with a period
    // only if it has no closing punctuation already.
    private func spoken(_ text: String, _ suffix: String?) -> String {
        guard let suffix else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ended = trimmed.last.map { ".?!…".contains($0) } ?? true
        return (ended ? trimmed : trimmed + ".") + " " + suffix
    }

    // The words a bubble stands for: the simplified version when it's shown and
    // ready, otherwise the original (never the "Simplifying…" / failure status).
    private func shownWords(for message: Message) -> String {
        let status = [Self.simplifyingText, Self.simplifyFailedText]
        if let simple = message.simpleText, message.showSimple, !simple.isEmpty, !status.contains(simple) {
            return simple
        }
        return message.text
    }

    private func bubbleAccessibilityHint(_ message: Message) -> String {
        if message.isUser {
            return message.sendFailed && !voiceManager.callEnded ? "Sends it again" : ""
        }
        if message.simpleText == Self.simplifyFailedText { return "Tries to simplify again" }
        return message.showSimple ? "Shows the original" : "Simplifies the wording"
    }

    // VoiceOver users (including braille display users) hear new dispatcher speech
    // as it becomes a bubble.
    private func announceDispatcher(_ text: String) {
        guard !text.isEmpty else { return }
        dispatcherSpeechTick += 1
        announce("Dispatcher: \(text)")
    }

    // Queued, so a second announcement doesn't cut off one still being read.
    private func announce(_ text: String) {
        let queued = NSAttributedString(string: text, attributes: [.accessibilitySpeechQueueAnnouncement: true])
        UIAccessibility.post(notification: .announcement, argument: queued)
    }

    // A reply the dispatcher didn't hear: tell VoiceOver users, once per failure.
    private func markFailed(at index: Int) {
        guard messages.indices.contains(index) else { return }
        let id = messages[index].id
        if locationMessageIDs[id] != nil {
            locationSentShort = nil
            // The location matters most: retry once on its own before showing the failure.
            if !retriedLocationIDs.contains(id), canDeliver {
                retriedLocationIDs.insert(id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    if canDeliver {
                        deliver(messageID: id)
                    } else if let i = messages.firstIndex(where: { $0.id == id }) {
                        markFailed(at: i) // call ended meanwhile: show it wasn't delivered
                    }
                }
                return
            }
        }
        guard !messages[index].sendFailed else { return }
        messages[index].sendFailed = true
        let words = messages[index].text.split(separator: " ").prefix(6).joined(separator: " ")
        announce("Not delivered: \(words)." + (voiceManager.callEnded || isEndingCall ? "" : " Double-tap the message to send it again."))
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("bottomID", anchor: .bottom)
            }
        }
    }

    private func displayText(for message: Message) -> String {
        shownWords(for: message)
    }

    private func simplifyFootnote(for message: Message) -> String {
        if message.simpleText == Self.simplifyingText {
            return Self.simplifyingText
        }
        if message.simpleText == Self.simplifyFailedText {
            return Self.simplifyFailedText
        }
        return message.showSimple ? "Tap to show original" : "Tap to simplify"
    }

    // MARK: - Start Call
    private func startCall() {

        voiceManager.onTranscriptionUpdate = { text, isFinal in
            DispatchQueue.main.async {
                let parsed = parseTranscript(text) ?? ""
                let cleaned = cleanedTranscriptPreview(parsed)

                guard !cleaned.isEmpty else { return }

                currentTranscript = cleaned
                silenceTimer?.invalidate()

                // A final result, or text arriving after the call ended (no timer
                // should be left running then): show it as a bubble right away.
                if isFinal || voiceManager.callEnded {
                    commitTranscript(force: true)
                    return
                }

                guard shouldShowLiveTranscript(cleaned) else {
                    return
                }

                silenceTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { _ in
                    commitTranscript(force: false)
                }
                if let silenceTimer {
                    RunLoop.main.add(silenceTimer, forMode: .common)
                }
            }
        }

        voiceManager.onReplyFailed = { text in
            // The intro (with the location in it) didn't play: send the location itself.
            // (Not a reply: a "My location: …" message contains the same text.)
            if isIntroWithLocation(text) {
                locationSentShort = nil
                lateLocation = currentFix
                introFailed = true
                introDone = true
                sendLateLocationIfAnswered()
                return
            }
            markReplyFailed(text)
        }

        voiceManager.onPlaybackStarted = { text in
            if isIntroWithLocation(text) { introStarted = true }
        }

        // "Location sent" only once the dispatcher heard it to the end.
        voiceManager.onPlaybackFinished = { text in
            if let message = messages.last(where: { $0.isUser && $0.text == text && !$0.sendFailed }) {
                if let short = locationMessageIDs[message.id] { locationSentShort = short }
            } else if isIntroWithLocation(text), let fix = currentFix,
                      voiceManager.introLocationSent == fix.spoken {
                locationSentShort = fix.short
            }
        }

        voiceManager.onSpeakingStateChange = { isSpeaking in
            DispatchQueue.main.async {
                isRemoteSpeaking = isSpeaking
            }
        }

        voiceManager.introCallerNumber = MedicalProfile.loadSaved()?.phoneNumber ?? ""
        savedAddresses = Self.profileAddresses()
        // The dispatcher is dialed once this is in, or after 5 s (VoIPView.locationWait).
        voiceManager.locationRequested()
        locationManager.requestFix(onCoordinates: { fix in
            voiceManager.setIntroLocation(fix.spoken, final: false)
        }) { fix in
            currentFix = fix
            let willRetry = fix == nil && !locationManager.isDenied
            locationLookup = fix != nil ? .found : (willRetry ? .retrying : .unavailable)
            if fix == nil && !willRetry {
                announce(locationManager.isDenied
                    ? "Location is off. Tell the dispatcher where you are."
                    : "Couldn't find your location. Tell the dispatcher where you are.")
            }
            voiceManager.setIntroLocation(fix?.spoken ?? "", final: true)
            // Dispatcher already dialed with no location or only coordinates, or the intro
            // didn't play: send it.
            if let fix, let sent = voiceManager.introLocationSent, introFailed || sent != fix.spoken {
                lateLocation = fix
                sendLateLocationIfAnswered()
            }
            // No fresh fix in time (e.g. GPS cold start): keep trying a little longer, and
            // send it as a message once it comes.
            if willRetry {
                locationManager.requestFix(maxWait: 15) { retry in
                    // "Send my location" joined this lookup and sends it itself.
                    guard !isRefreshingLocation, !voiceManager.callEnded else { return }
                    guard let retry, currentFix == nil else {
                        if retry == nil, currentFix == nil {
                            locationLookup = .unavailable
                            announce("Couldn't find your location. Tell the dispatcher where you are.")
                        }
                        return
                    }
                    currentFix = retry
                    locationLookup = .found
                    lateLocation = retry
                    sendLateLocationIfAnswered()
                }
            }
        }

        voiceManager.fetchToken {
            voiceManager.makeCall(to: callNumber)
        }
    }

    // MARK: - Location

    enum LocationLookup { case finding, retrying, found, unavailable }

    // What the dispatcher knows about where the user is, and the buttons to tell them more.
    private var locationBar: some View {
        Group {
            if isKeyboardVisible {
                // Shrink to one line while typing so the newest dispatcher message stays visible.
                HStack(spacing: 6) {
                    Image(systemName: locationIcon)
                    Text(locationText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Label {
                        Text(locationText)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: locationIcon)
                    }
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .accessibilityElement(children: .combine)

                    // Buttons wrap below each other when they don't fit side by side.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { locationButtons }
                        VStack(alignment: .leading, spacing: 8) { locationButtons }
                    }
                }
            }
        }
        // Outside the message list's scroll view: capped so it can't crowd out the conversation.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    @ViewBuilder private var locationButtons: some View {
        if locationManager.isDenied {
            // Restricted (e.g. parental controls) can't be changed in Settings.
            if locationManager.canTurnOn {
                Button("Turn on location") { LocationManager.openSettings() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityHint("Opens Settings. The call stays connected.")
            }
        } else if locationLookup != .finding {
            Button {
                sendCurrentLocation()
            } label: {
                if isRefreshingLocation {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Send my location", systemImage: "location.fill")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(!canDeliver || isRefreshingLocation)
            .accessibilityLabel(isRefreshingLocation ? "Finding your location" : "Send my location")
        }

        // Only when there's no current location: a saved address may not be where they are.
        // A menu, so the user sees which address goes before it's sent.
        if (locationManager.isDenied || locationLookup == .unavailable || locationLookup == .retrying),
           !savedAddresses.isEmpty {
            Menu {
                Section("Tell the dispatcher this address") {
                    ForEach(savedAddresses, id: \.self) { address in
                        Button(address) {
                            sendLocationMessage(
                                "An address saved in my profile, which may not be where I am now: \(address).",
                                short: "saved address \(address) (may not be where you are)")
                        }
                    }
                }
            } label: {
                Label("Send a saved address", systemImage: "house.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(!canDeliver)
            .accessibilityHint("Choose one of the addresses in your profile.")
        }
    }

    private var locationText: String {
        if locationManager.isDenied { return "Location is off. Tell the dispatcher where you are." }
        switch locationLookup {
        case .finding:
            return "Finding your location…"
        case .retrying:
            return "Still looking for your location… You can tell the dispatcher where you are."
        case .unavailable:
            return "Couldn't find your location. Tell the dispatcher where you are."
        case .found:
            if let locationSentShort { return "Location sent: \(locationSentShort)" }
            return "Your location: \(currentFix?.short ?? "")"
        }
    }

    private var locationIcon: String {
        if locationManager.isDenied || locationLookup == .unavailable { return "location.slash" }
        return locationSentShort == nil ? "location" : "location.fill"
    }

    // The profile's addresses with anything in them, each as one line, without repeats.
    private static func profileAddresses() -> [String] {
        var lines: [String] = []
        for address in MedicalProfile.loadSaved()?.addresses ?? [] {
            let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
            let stateZip = [trim(address.state), trim(address.zip)].filter { !$0.isEmpty }.joined(separator: " ")
            let line = [trim(address.street), trim(address.city), stateZip]
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            if !line.isEmpty && !lines.contains(line) { lines.append(line) }
        }
        return lines
    }

    // A fresh fix, sent as a message (the user may have moved, or the dispatcher asked).
    private func sendCurrentLocation() {
        isRefreshingLocation = true
        locationManager.requestFix { fix in
            isRefreshingLocation = false
            guard let fix else {
                locationLookup = .unavailable
                return
            }
            currentFix = fix
            locationLookup = .found
            lateLocation = nil // this one is newer
            sendLocationMessage("My location: \(fix.spoken).", short: fix.short)
        }
    }

    // The server's intro, carrying the location (not a "My location: …" reply, which
    // contains the same text).
    private func isIntroWithLocation(_ text: String) -> Bool {
        guard let sent = voiceManager.introLocationSent, !sent.isEmpty, text.contains(sent) else { return false }
        return !messages.contains { $0.isUser && $0.text == text }
    }

    private func sendLateLocationIfAnswered() {
        guard let fix = lateLocation, canDeliver, introDone else { return }
        lateLocation = nil
        sendLocationMessage("My location: \(fix.spoken).", short: fix.short)
        announce("Sending your location to the dispatcher.")
    }

    // Sent like a typed reply, so it shows as a bubble and gets the same retry handling.
    private func sendLocationMessage(_ text: String, short: String) {
        guard canDeliver else { return }
        let message = Message(text: text, isUser: true)
        messages.append(message)
        locationMessageIDs[message.id] = short
        deliver(messageID: message.id)
    }

    // MARK: - End Call
    private func endCall() {
        // Call already over (or never started): just close the screen.
        if voiceManager.callEnded {
            leaveChat()
            return
        }
        // Keep this screen (and the call manager) alive until the goodbye has
        // played and the call is down; onChange(of: callEnded) then closes it,
        // or leaves it open if there's an endNotice to read.
        isEndingCall = true
        voiceManager.gracefulHangUp()
    }

    private func leaveChat() {
        withAnimation(.easeInOut) {
            inChat = false
        }
    }

    // MARK: - Commit transcript as a new message bubble
    private func commitTranscript(force: Bool = false) {
        let cleaned = cleanedTranscriptPreview(currentTranscript)

        guard !cleaned.isEmpty else {
            currentTranscript = ""
            return
        }

        guard force || shouldCommitTranscript(cleaned) else {
            return
        }

        if lastStableTranscript == cleaned {
            currentTranscript = ""
            return
        }

        if messages.last?.isUser == false,
           messages.last?.text == cleaned {
            currentTranscript = ""
            lastStableTranscript = cleaned
            return
        }

        let now = Date()
        if let lastIdx = messages.indices.last,
           !messages[lastIdx].isUser,
           let lastCommit = lastCommitTime,
           now.timeIntervalSince(lastCommit) < 5.0 {

            let existing = messages[lastIdx].text
            let existingNorm = existing.lowercased().trimmingCharacters(in: .whitespaces)
            let cleanedNorm  = cleaned.lowercased()

            if cleanedNorm.hasPrefix(existingNorm) {
                // New text is an extension of existing — replace rather than append
                // e.g. "Do you have money" → "Do you have money in the account?"
                messages[lastIdx].text = cleaned
                // Only the new words: announcements are queued, so repeating the whole
                // growing bubble would leave VoiceOver behind the live call.
                announceDispatcher(newWords(in: cleaned, after: existing.count))
            } else if existingNorm.hasPrefix(cleanedNorm) {
                // Existing is already a superset — skip this duplicate chunk
                lastStableTranscript = cleaned
                currentTranscript    = ""
                return
            } else {
                // Genuinely new content — append
                messages[lastIdx].text += " " + cleaned
                announceDispatcher(cleaned)
            }
            messages[lastIdx].simpleText = nil
            messages[lastIdx].showSimple = false
        } else {
            messages.append(Message(text: cleaned, isUser: false))
            announceDispatcher(cleaned)
        }

        lastStableTranscript = cleaned
        lastCommitTime = now
        currentTranscript = ""

        if let latestDispatcher = messages.last(where: { !$0.isUser })?.text {
            refreshProfileAutofill(for: latestDispatcher)
        }
    }

    // The text after the first `count` characters, starting at a word boundary: if
    // "Unit 12" became "Unit 123", announce "123", not "3".
    private func newWords(in text: String, after count: Int) -> String {
        guard count >= 0, count < text.count else { return "" }
        var start = text.index(text.startIndex, offsetBy: count)
        // Walk back only when the new text starts inside a word (no space on either side).
        while start > text.startIndex, !text[start].isWhitespace,
              !text[text.index(before: start)].isWhitespace {
            start = text.index(before: start)
        }
        return String(text[start...]).trimmingCharacters(in: .whitespaces)
    }

    private func parseTranscript(_ raw: String) -> String? {
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let transcript = json["transcript"] as? String {
            return transcript
        }
        return raw.isEmpty ? nil : raw
    }

    private func cleanedTranscriptPreview(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shouldShowLiveTranscript(_ text: String) -> Bool {
        text.count >= 6
    }

    private func shouldCommitTranscript(_ text: String) -> Bool {
        text.count >= 12
    }

    // MARK: - Send Message
    private func sendMessage() {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        inputText = ""
        profileAutofillSuggestion = nil
        descriptions.removeAll()
        addedDescriptionIDs.removeAll()
        let message = Message(text: trimmed, isUser: true)
        messages.append(message)
        deliver(messageID: message.id)
    }

    // Sends a typed reply to the dispatcher and marks it if the server rejects it.
    private func deliver(messageID: UUID) {
        guard canDeliver,
              let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[index].sendFailed = false
        // A 200 only means queued: "Location sent" waits for onPlaybackFinished.
        voiceManager.speak(messages[index].text) { ok in
            guard !ok, let i = messages.firstIndex(where: { $0.id == messageID }) else { return }
            markFailed(at: i)
        }
    }

    // The server accepted this reply but the dispatcher never heard it: mark the
    // bubble so the user can tap to resend it. With identical texts, mark the most
    // recent one not already marked (two failures mark two bubbles).
    private func markReplyFailed(_ text: String) {
        guard let i = messages.lastIndex(where: { $0.isUser && $0.text == text && !$0.sendFailed }) else { return }
        markFailed(at: i)
    }

    // MARK: - Image analysis
    private func analyze(_ uiImage: UIImage) async {
        isLoading = true
        errorMessage = nil
        descriptions = []
        addedDescriptionIDs = []

        do {
            descriptions = try await FireworksService.analyzeImage(uiImage)
        } catch {
            errorMessage = "Failed to analyze image."
        }

        isLoading = false
    }

    private static let simplifyFailedText = "Unable to simplify (tap to retry)"
    private static let simplifyingText = "Simplifying…"

    private func handleMessageTap(_ message: Binding<Message>) {
        let failed = message.wrappedValue.simpleText == Self.simplifyFailedText

        if message.wrappedValue.showSimple && !failed {
            message.wrappedValue.showSimple = false
            return
        }

        if let simpleText = message.wrappedValue.simpleText,
           !simpleText.isEmpty,
           simpleText != Self.simplifyingText,
           !failed {
            message.wrappedValue.showSimple = true
            return
        }

        // The model handles one message at a time; a second request would be
        // dropped and read back the first message's output.
        guard simplifyingMessageID == nil, !llm.running else { return }

        let messageID = message.wrappedValue.id
        let originalText = message.wrappedValue.text
        simplifyingMessageID = messageID

        // Show immediate feedback in the footnote while keeping the dispatcher's text visible
        message.wrappedValue.simpleText = Self.simplifyingText
        message.wrappedValue.showSimple = false

        print("LLM: tap registered — requesting simplification")
        Task { @MainActor in
            await llm.generate(prompt: originalText, type: 0)
            let output = llm.output.trimmingCharacters(in: .whitespacesAndNewlines)
            simplifyingMessageID = nil

            // Look the message up again: the list may have changed while waiting.
            guard let i = messages.firstIndex(where: { $0.id == messageID }) else { return }
            guard messages[i].text == originalText else {
                // More transcript was added meanwhile; this output is stale.
                messages[i].simpleText = nil
                messages[i].showSimple = false
                return
            }
            if llm.lastError != nil || output.isEmpty {
                print("LLM: simplification failed (\(llm.lastError ?? "empty output"))")
                messages[i].simpleText = Self.simplifyFailedText
                messages[i].showSimple = false
            } else {
                messages[i].simpleText = output
                messages[i].showSimple = true
            }
        }
    }
}

private struct GrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    /// A change to this asks the text view to become first responder.
    var focusRequest: Int = 0
    var onBeginEditing: () -> Void = {}

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.isScrollEnabled = true
        textView.backgroundColor = .clear
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.accessibilityLabel = "Message to dispatcher"
        textView.textContainerInset = UIEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.returnKeyType = .default
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if focusRequest != context.coordinator.lastFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { uiView.becomeFirstResponder() }
        }
        if uiView.text != text {
            uiView.text = text
        }

        DispatchQueue.main.async {
            // Before the first layout the width is 0 and every line wraps: skip it.
            guard uiView.bounds.width > 0 else { return }
            let fittingSize = CGSize(width: uiView.bounds.width, height: .greatestFiniteMagnitude)
            let height = min(max(uiView.sizeThatFits(fittingSize).height, 44), 120)
            if abs(measuredHeight - height) > 0.5 { measuredHeight = height }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: GrowingTextView
        var lastFocusRequest: Int

        init(_ parent: GrowingTextView) {
            self.parent = parent
            self.lastFocusRequest = parent.focusRequest
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onBeginEditing()
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            let fittingSize = CGSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)
            let height = min(max(textView.sizeThatFits(fittingSize).height, 44), 120)
            if abs(parent.measuredHeight - height) > 0.5 { parent.measuredHeight = height }
        }
    }
}


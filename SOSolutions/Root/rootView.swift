//
//  rootView.swift
//  SOSolutions
//
//  Created by Dee Hay on 2/3/26.
//

import SwiftUI

struct rootView: View {
    @State private var isSignedIn = true
    @State private var inChat = false
    @State private var callNumber: String = ""
    // Bumped by "Try again" on a failed call: a new id gives a fresh call screen
    // (and a fresh TwilioVoiceManager) that dials again.
    @State private var callAttempt = 0
    @State private var retryDraft = ""
    
    var body: some View {
        Group {
            if !isSignedIn {
                // SignInView(isSignedIn: $isSignedIn, username: $username)
            } else if inChat {
                ChatViewTest(inChat: $inChat, callNumber: $callNumber, initialDraft: retryDraft) { draft in
                    retryDraft = draft
                    callAttempt += 1
                }
                .id(callAttempt)
            } else {
                mainView(inChat: $inChat, callNumber: $callNumber)
            }
        }
        .task {
            // Pre-download and load the on-device simplifier at app launch so it is ready
            // before the user places their first call (coalesced via LLMEvaluator.shared).
            try? await LLMEvaluator.shared.load()
        }
        .onAppear {
           //  checkForExistingUser()
        }
        .onChange(of: inChat) { _, nowInChat in
            // A draft carries over only between attempts of the same call.
            if !nowInChat { retryDraft = "" }
        }
    }
//    private func checkForExistingUser() {
//        if let storedUserID = KeychainSrvc.load(keychainKeys.appleUserID) {
//            username = KeychainSrvc.load(keychainKeys.fullName) ?? "User"
//            isSignedIn = true
//            print("Returning user: \(storedUserID)")
//        }
//    }
}

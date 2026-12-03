//
//  mainView.swift
//  SOSolutions
//
//  Created by Dee Hay on 2/3/26.
//

import SwiftUI

struct mainView: View {
    
    @Binding var inChat: Bool
    // Name from the saved medical profile; empty until the user enters one.
    @State private var username: String = ""
    @State private var showYesNo: Bool = false
    @State private var showMedicalHistory: Bool = false
    @State private var selectedNumberOption: String = ""
    @State private var customPhoneNumber: String = ""
    @Binding var callNumber: String
    
    @FocusState private var isCustomNumberFocused: Bool
    @State private var showContactPicker = false
    // A number to put in the Custom field (picked from Contacts, or the custom number
    // of the call we just left): switching to "Custom" clears the field, so the switch
    // fills it from here instead.
    @State private var pendingCustomNumber: String?

    let phoneNumbers = SecretsHelper.getPhoneNumbers()
    private let customOption = "Custom Number"
    private let customFieldID = "customPhoneNumberField"
    
    private var isUsingCustomNumber: Bool {
        selectedNumberOption == customOption
    }
    
    private var effectiveCallNumber: String {
        isUsingCustomNumber ? customPhoneNumber : selectedNumberOption
    }
    
    private var normalizedCallNumber: String {
        SecretsHelper.normalizeToE164(effectiveCallNumber)
            ?? effectiveCallNumber.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isValidCallNumber: Bool {
        SecretsHelper.normalizeToE164(effectiveCallNumber) != nil
    }

    // True when the field has valid content that differs from its E.164 form —
    // i.e. the user typed "5185551234" and we'll convert it to "+15185551234".
    private var needsNormalizationPreview: Bool {
        isUsingCustomNumber && isValidCallNumber && customPhoneNumber != normalizedCallNumber
    }
    
    private var greeting: String {
        let first = username.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? "Welcome" : "Hi, \(first)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Bar - Name / Medical History Buttons
            HStack {
                // One line: a greeting that wraps or grows moves the call button.
                Text(greeting)
                    .font(.title2.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)

                Spacer()

                // Not red: red means hang up / cancel elsewhere.
                Button {
                    showMedicalHistory = true
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "cross.case.fill")
                            .font(.title)
                        Text("Medical info")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: 44, minHeight: 44)
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                // Label only: replacing the element (children: .ignore) can drop the
                // button's double-tap action.
                .accessibilityLabel("Medical info")
            }
            .padding()
            .overlay(
                Rectangle()
                    .frame(height: 2)
                    .foregroundStyle(Color.blue),
                alignment: .bottom
            )
            
            Spacer()
            
            // Big green phone button
            Button {
                withAnimation {
                    showYesNo.toggle()
                }
            } label: {
                // Up to 320 pt, smaller when the screen (or large text) leaves less room.
                Circle()
                    .fill(Color.green)
                    .overlay {
                        Image(systemName: "phone.fill")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(Color.white)
                            .scaleEffect(0.55) // icon stays in proportion at any size
                    }
                    .frame(maxWidth: 320, maxHeight: 320)
                    .aspectRatio(1, contentMode: .fit)
                    .padding(.horizontal, 24)
            }
            // Sized before the Spacers, so it gets up to 320 pt rather than a third of the gap.
            .layoutPriority(1)
            .accessibilityLabel("Call")
            .accessibilityHint("Asks you to confirm before calling")
            
            // YES/NO Buttons
            if showYesNo {
                // Say what YES confirms, or why it can't be pressed yet.
                Group {
                    if isValidCallNumber {
                        // The number on one line, shrinking if needed: broken mid-digits it
                        // can be misread just before the user confirms.
                        VStack(spacing: 2) {
                            Text("Call")
                            Text(SecretsHelper.displayFormat(normalizedCallNumber) + "?")
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        }
                        .font(.title2)
                        .fontWeight(.semibold)
                        .accessibilityElement(children: .combine)
                    } else {
                        Label("Choose or enter a valid number below.", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(.primary)
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true) // the circle shrinks, not the number
                .padding(.top, 24)
                .padding(.horizontal, 20)
                .transition(.opacity)

                HStack(spacing: 32) {
                    Button {
                        callNumber = normalizedCallNumber
                        isCustomNumberFocused = false
                        
                        withAnimation {
                            inChat = true
                        }
                    } label: {
                        Text("YES")
                            .fontWeight(.bold)
                            .font(.title)
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .background(isValidCallNumber ? Color.green : Color.gray)
                            .foregroundStyle(Color.black)
                            .cornerRadius(32)
                    }
                    .disabled(!isValidCallNumber)
                    
                    Button {
                        isCustomNumberFocused = false
                        
                        withAnimation {
                            showYesNo.toggle()
                        }
                    } label: {
                        Text("NO")
                            .fontWeight(.bold)
                            .font(.title)
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .background(Color.red)
                            .foregroundStyle(Color.black)
                            .cornerRadius(32)
                    }
                }
                .padding(.top, 16)
                .padding(.horizontal, 20)
                .transition(.opacity)
            }
            
            Spacer()
            
            // Number Selector — chips
            VStack(alignment: .leading, spacing: 14) {
                Text("Call number")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)

                // Saved numbers scroll; Custom and Contacts always show on their own row
                // (they used to sit off screen at the end of the scrolling row).
                if !phoneNumbers.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(phoneNumbers, id: \.self) { option in
                                numberChip(SecretsHelper.displayFormat(option), icon: nil, option: option)
                            }
                        }
                        .padding(.horizontal)
                    }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { otherNumberChips }
                    VStack(alignment: .leading, spacing: 10) { otherNumberChips }
                }
                .padding(.horizontal)

                if isUsingCustomNumber {
                    VStack(alignment: .leading, spacing: 6) {
                        // The number pad has no return key, and a keyboard toolbar may not show
                        // here (no NavigationStack), so Done sits beside the field.
                        HStack(spacing: 12) {
                            TextField("e.g. +15185551234", text: $customPhoneNumber)
                                .id(customFieldID)
                                .keyboardType(.phonePad)
                                .textContentType(.telephoneNumber)
                                .font(.title3)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)
                                .background(Color(.secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(
                                            !customPhoneNumber.isEmpty && !isValidCallNumber
                                                ? Color.red.opacity(0.6)
                                                : Color.gray.opacity(0.2),
                                            lineWidth: 1
                                        )
                                )
                                .focused($isCustomNumberFocused)

                            if isCustomNumberFocused {
                                Button("Done") { finishCustomNumber() }
                                    .fontWeight(.semibold)
                                    .frame(minHeight: 44)
                            }
                        }

                        if !customPhoneNumber.isEmpty && !isValidCallNumber {
                            Text("Enter a valid phone number")
                                .fixedSize(horizontal: false, vertical: true)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.horizontal, 4)
                        } else if needsNormalizationPreview {
                            Text("Will dial: \(SecretsHelper.displayFormat(normalizedCallNumber))")
                                .fixedSize(horizontal: false, vertical: true)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        }
                    }
                    .padding(.horizontal)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.bottom, 16)
            
            Rectangle()
                .frame(height: 2)
                .foregroundStyle(Color.blue)
        }
        .onAppear {
            loadUsername()
            if selectedNumberOption.isEmpty {
                if callNumber.isEmpty {
                    selectedNumberOption = phoneNumbers.first ?? customOption
                    callNumber = phoneNumbers.first ?? ""
                } else if phoneNumbers.contains(callNumber) {
                    selectedNumberOption = callNumber
                } else {
                    pendingCustomNumber = callNumber
                    selectedNumberOption = customOption
                }
            }
        }
        .onChange(of: selectedNumberOption) { _, newValue in
            if newValue == customOption {
                customPhoneNumber = pendingCustomNumber ?? ""
                callNumber = customPhoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
                let prefilled = pendingCustomNumber != nil
                pendingCustomNumber = nil

                if !prefilled {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        isCustomNumberFocused = true
                    }
                }
            } else {
                isCustomNumberFocused = false
                callNumber = newValue
            }
        }
        .onChange(of: customPhoneNumber) { _, newValue in
            if isUsingCustomNumber {
                callNumber = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        .background(
            ContactPickerRepresentable(isPresented: $showContactPicker) { number in
                if isUsingCustomNumber {
                    customPhoneNumber = number
                } else {
                    pendingCustomNumber = number
                    selectedNumberOption = customOption
                }
            }
            .frame(width: 0, height: 0)
        )
        .sheet(isPresented: $showMedicalHistory, onDismiss: loadUsername) {
            MedicalHistoryView()
        }
    }

    @ViewBuilder private var otherNumberChips: some View {
        numberChip("Custom", icon: "pencil", option: customOption)

        Button {
            showContactPicker = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle")
                    .font(.footnote.weight(.medium))
                Text("Contacts")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(Color(.secondarySystemBackground))
            .foregroundStyle(Color.accentColor)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.accentColor.opacity(0.4), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func numberChip(_ title: String, icon: String?, option: String) -> some View {
        let isSelected = selectedNumberOption == option
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                selectedNumberOption = option
            }
        } label: {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.footnote.weight(.medium))
                }
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(isSelected ? Color.accentColor : Color(.secondarySystemBackground))
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(isSelected ? Color.clear : Color.gray.opacity(0.3), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func finishCustomNumber() {
        if let normalized = SecretsHelper.normalizeToE164(customPhoneNumber) {
            customPhoneNumber = normalized
        }
        isCustomNumberFocused = false
    }

    private func loadUsername() {
        username = MedicalProfile.loadSaved()?.name
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

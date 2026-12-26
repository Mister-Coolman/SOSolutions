import SwiftUI
// =====================================================
// SINGLE FILE MEDICAL HISTORY SYSTEM
// - One user only
// - JSON saved locally
// - ALSO syncs to iCloud when signed in
// - Dynamic lists
// - Swipe to delete
// - Edit inline
// =====================================================
// MARK: - DATA MODELS
struct MedicalProfile: Codable, Equatable {
    var name: String = ""
    var dateOfBirth: Date = Date()
    // False until the user sets a date. Profiles saved before this field existed decode
    // as set (see init(from:)), since their date may be real.
    var dateOfBirthSet: Bool = false
    var phoneNumber: String = ""

    var addresses: [Address] = []
    var medications: [Medication] = []
    var allergies: [String] = []
    var illnesses: [String] = []
}
extension MedicalProfile {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        dateOfBirth = try c.decodeIfPresent(Date.self, forKey: .dateOfBirth) ?? Date()
        dateOfBirthSet = try c.decodeIfPresent(Bool.self, forKey: .dateOfBirthSet)
            ?? c.contains(.dateOfBirth)
        phoneNumber = try c.decodeIfPresent(String.self, forKey: .phoneNumber) ?? ""
        addresses = try c.decodeIfPresent([Address].self, forKey: .addresses) ?? []
        medications = try c.decodeIfPresent([Medication].self, forKey: .medications) ?? []
        allergies = try c.decodeIfPresent([String].self, forKey: .allergies) ?? []
        illnesses = try c.decodeIfPresent([String].self, forKey: .illnesses) ?? []
    }

    /// Where the profile is saved on this device.
    static var savedFileURL: URL {
        FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("medicalProfile.json")
    }

    /// The profile saved on this device, or nil if none has been saved yet.
    static func loadSaved() -> MedicalProfile? {
        let url = savedFileURL
        guard let data = try? Data(contentsOf: url),
              let profile = try? JSONDecoder().decode(MedicalProfile.self, from: data) else {
            return nil
        }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                               ofItemAtPath: url.path)
        return profile
    }

    /// True if at least one field has user-entered data worth suggesting during a call.
    var hasAnyAutofillData: Bool {
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !trim(name).isEmpty || dateOfBirthSet || !trim(phoneNumber).isEmpty { return true }
        if addresses.contains(where: { !trim($0.street).isEmpty || !trim($0.city).isEmpty }) { return true }
        if medications.contains(where: { !trim($0.name).isEmpty }) { return true }
        if allergies.contains(where: { !trim($0).isEmpty }) { return true }
        if illnesses.contains(where: { !trim($0).isEmpty }) { return true }
        return false
    }

    /// Deterministically formats exact saved profile values for the requested fields.
    /// Empty fields are omitted (never fabricates "none" or "no allergies").
    func autofillReply(for fields: [MedicalProfileField]) -> String? {
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        var parts: [String] = []

        for field in fields {
            switch field {
            case .name:
                let v = trim(name)
                if !v.isEmpty { parts.append("My name is \(v).") }
            case .dob:
                if dateOfBirthSet {
                    let formatted = DateFormatter.localizedString(from: dateOfBirth, dateStyle: .medium, timeStyle: .none)
                    parts.append("My date of birth is \(formatted).")
                }
            case .phone:
                let v = trim(phoneNumber)
                if !v.isEmpty { parts.append("My callback number is \(v).") }
            case .address:
                let formatted = addresses.compactMap { addr -> String? in
                    let stateZip = [trim(addr.state), trim(addr.zip)].filter { !$0.isEmpty }.joined(separator: " ")
                    let line = [trim(addr.street), trim(addr.city), stateZip]
                        .filter { !$0.isEmpty }
                        .joined(separator: ", ")
                    return line.isEmpty ? nil : line
                }
                if let first = formatted.first {
                    parts.append("My saved address is \(first).")
                }
            case .medications:
                let meds = medications.compactMap { med -> String? in
                    let n = trim(med.name)
                    guard !n.isEmpty else { return nil }
                    let details = [trim(med.dosage), trim(med.frequency)].filter { !$0.isEmpty }.joined(separator: " ")
                    return details.isEmpty ? n : "\(n) (\(details))"
                }
                if !meds.isEmpty {
                    parts.append("My medications: \(meds.joined(separator: ", ")).")
                }
            case .allergies:
                let items = allergies.map(trim).filter { !$0.isEmpty }
                if !items.isEmpty {
                    parts.append("My allergies: \(items.joined(separator: ", ")).")
                }
            case .illnesses:
                let items = illnesses.map(trim).filter { !$0.isEmpty }
                if !items.isEmpty {
                    parts.append("My medical conditions: \(items.joined(separator: ", ")).")
                }
            }
        }

        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

struct Address: Codable, Identifiable, Equatable {
    var id = UUID()
    var street: String = ""
    var city: String = ""
    var state: String = ""
    var zip: String = ""
}
struct Medication: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String = ""
    var dosage: String = ""
    var frequency: String = ""
}
// MARK: - MAIN VIEW
struct MedicalHistoryView: View {
    
    @Environment(\.dismiss) private var dismiss
    @State private var profile = MedicalProfile()
    // The profile as it was when the sheet opened: Cancel puts it back (edits autosave).
    @State private var original: MedicalProfile?
    // The date picker is showing, but no date counts until the user picks one.
    @State private var showDatePicker = false
    
    private let cloudStore = NSUbiquitousKeyValueStore.default
    
    var body: some View {
        NavigationStack {
            Form {
                
                // MARK: BASIC INFO
                Section("Basic Information") {
                    labeledField("Full name", text: $profile.name)
                    // Not filled in until the user picks a date: showing the picker (with
                    // a placeholder date) doesn't count as entering one.
                    if profile.dateOfBirthSet || showDatePicker {
                        DatePicker(selection: dateOfBirthBinding, in: ...Date(), displayedComponents: .date) {
                            Text(profile.dateOfBirthSet ? "Date of Birth" : "Date of Birth (not set)")
                        }
                        // Picking the placeholder date itself doesn't fire the binding.
                        if !profile.dateOfBirthSet {
                            Button("Use This Date") { profile.dateOfBirthSet = true }
                        }
                    } else {
                        Button("Add Date of Birth") {
                            profile.dateOfBirth = Calendar.current.date(byAdding: .year, value: -30, to: Date()) ?? Date()
                            showDatePicker = true
                        }
                    }
                    labeledField("Callback number", text: $profile.phoneNumber, prompt: "e.g. +15185551234")
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                }
                
                
                // MARK: ADDRESSES
                Section {
                    ForEach($profile.addresses) { $address in
                        VStack(alignment: .leading, spacing: 6) {
                            labeledField("Street", text: $address.street, prompt: "e.g. 12 Main St, Apt 4", wraps: true)
                            labeledField("City", text: $address.city)
                            labeledField("State", text: $address.state)
                            labeledField("ZIP", text: $address.zip)
                        }
                        .padding(.vertical, 4)
                    }
                    .onDelete { indexSet in
                        profile.addresses.remove(atOffsets: indexSet)
                    }
                    
                    Button("Add Address") {
                        profile.addresses.append(Address())
                    }
                } header: {
                    Text("Addresses")
                }
                
                
                // MARK: MEDICATIONS
                Section {
                    ForEach($profile.medications) { $med in
                        VStack(alignment: .leading, spacing: 6) {
                            labeledField("Medication", text: $med.name, prompt: "e.g. Warfarin", wraps: true)
                            labeledField("Dosage", text: $med.dosage)
                            labeledField("How often", text: $med.frequency)
                        }
                        .padding(.vertical, 4)
                    }
                    .onDelete { indexSet in
                        profile.medications.remove(atOffsets: indexSet)
                    }
                    
                    Button("Add Medication") {
                        profile.medications.append(Medication())
                    }
                } header: {
                    Text("Medications")
                }
                
                
                // MARK: ALLERGIES
                Section {
                    ForEach(profile.allergies.indices, id: \.self) { i in
                        TextField("Allergy", text: safeBinding(\.allergies, i))
                    }
                    .onDelete { indexSet in
                        profile.allergies.remove(atOffsets: indexSet)
                    }
                    
                    Button("Add Allergy") {
                        profile.allergies.append("")
                    }
                } header: {
                    Text("Allergies")
                }
                
                
                // MARK: ILLNESSES
                Section {
                    ForEach(profile.illnesses.indices, id: \.self) { i in
                        TextField("Illness", text: safeBinding(\.illnesses, i))
                    }
                    .onDelete { indexSet in
                        profile.illnesses.remove(atOffsets: indexSet)
                    }
                    
                    Button("Add Illness") {
                        profile.illnesses.append("")
                    }
                } header: {
                    Text("Past / Current Illnesses")
                }
            }
            .navigationTitle("Medical History")
            .toolbar {
                // Changes save as you type, so the actions are Cancel (undo them) and Done.
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if let original {
                            profile = original
                            saveProfile()
                        }
                        dismiss()
                    }
                }

                // No EditButton: its "Done" would sit next to this one. Swipe a row to delete.
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveProfile()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                loadProfile()
                if original == nil { original = profile }
            }
            
            // iOS 17 change observer
            .onChange(of: profile) { _, _ in
                saveProfile()
            }
        }
    }
    
    
    // =====================================================
    // MARK: - STORAGE HELPERS
    // =====================================================
    
    // Picking a date is what marks it as entered.
    private var dateOfBirthBinding: Binding<Date> {
        Binding(
            get: { profile.dateOfBirth },
            set: {
                profile.dateOfBirth = $0
                profile.dateOfBirthSet = true
            }
        )
    }

    // A visible label above each field: placeholders alone vanish once the form is
    // filled in, leaving values like "12144" with no meaning. `wraps` lets long values
    // (street, medication) show in full instead of truncating.
    @ViewBuilder
    private func labeledField(_ label: String, text: Binding<String>, prompt: String? = nil, wraps: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true) // the field itself is labeled
            if wraps {
                TextField(label, text: text, prompt: prompt.map { Text($0) }, axis: .vertical)
            } else {
                TextField(label, text: text, prompt: prompt.map { Text($0) })
            }
        }
    }

    // A binding to one row that can't crash when the row is deleted while a
    // TextField still holds the old index (a known SwiftUI hazard with indices).
    private func safeBinding(_ list: WritableKeyPath<MedicalProfile, [String]>, _ i: Int) -> Binding<String> {
        Binding(
            get: { i < profile[keyPath: list].count ? profile[keyPath: list][i] : "" },
            set: { if i < profile[keyPath: list].count { profile[keyPath: list][i] = $0 } }
        )
    }

    /// Always save locally (for preview + testing)
    private func localFileURL() -> URL {
        MedicalProfile.savedFileURL
    }
    
    /// If signed in, use Apple user ID as iCloud key
//    private func cloudKey() -> String? {
//        guard let userID = KeychainSrvc.load(keychainKeys.appleUserID) else {
//            return nil
//        }
//        return "medicalProfile_\(userID)"
//    }
    
    
    // =====================================================
    // MARK: - SAVE
    // =====================================================
    
    private func saveProfile() {
        do {
            let data = try JSONEncoder().encode(profile)
            
            // ALWAYS SAVE LOCAL (testing + offline)
            try data.write(to: localFileURL(), options: [.atomic, .completeFileProtection])
            
            // ALSO SAVE TO ICLOUD IF SIGNED IN
//            if let key = cloudKey() {
//                cloudStore.set(data, forKey: key)
//                cloudStore.synchronize()
//            }
            
        } catch {
            print("SAVE ERROR:", error)
        }
    }
    
    
    // =====================================================
    // MARK: - LOAD
    // =====================================================
    
    private func loadProfile() {
        do {
            
//            // TRY ICLOUD FIRST (if signed in)
//            if let key = cloudKey(),
//               let data = cloudStore.data(forKey: key) {
//                profile = try JSONDecoder().decode(MedicalProfile.self, from: data)
//                return
//            }
            
            // FALL BACK TO LOCAL FILE
            let data = try Data(contentsOf: localFileURL())
            profile = try JSONDecoder().decode(MedicalProfile.self, from: data)
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                   ofItemAtPath: localFileURL().path)
            
        } catch {
            print("No saved profile yet")
        }
    }
}

// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

struct SylphySettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SylphySettings(name: "")
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("Node name", text: $settings.name)
                SecureField("Network key", text: $settings.key)
                TextField("Endpoint address", text: $settings.endpoint)
                    .keyboardType(.URL)
            } header: {
                Text("Network")
            } footer: {
                Text("Use a unique node name, your 64-digit hexadecimal key and a ws:// or wss:// endpoint. Clear the key and endpoint to disconnect.")
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Sylphy")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            do { settings = try SylphySettings.load() }
            catch { self.error = error.localizedDescription }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    do {
                        settings.name = settings.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.key = settings.key.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.endpoint = settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                        try settings.save()
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }
}
#endif

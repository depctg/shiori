// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

struct SylphySettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SylphySettings(name: "")
    private enum Authentication { case off, service, token }
    @State private var auth: Authentication = .off
    @State private var clientID = ""
    @State private var secret = ""
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("Node name", text: $settings.name)
                SecureField("Network key", text: $settings.key)
                TextField("Endpoint address (optional)", text: Binding(get: { settings.endpoint }, set: { value in
                    // Don't send saved credentials to a different destination.
                    if settings.endpoint != value { clearCredentials(); auth = .off }
                    settings.endpoint = value
                }))
                    .keyboardType(.URL)
            } header: {
                Text("Network")
            } footer: {
                Text("Enter your 64-digit hexadecimal network key to discover nearby Sylphy servers. For a remote server, add a ws://, wss:// or https:// endpoint.")
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            if !settings.endpoint.isEmpty {
                Section {
                    Picker("Authentication", selection: Binding(get: { auth }, set: { method in
                        if method != auth { clearCredentials() }
                        auth = method
                    })) {
                        Text("Off").tag(Authentication.off)
                        Text("Service Token").tag(Authentication.service)
                        Text("Access Token").tag(Authentication.token)
                    }
                    if auth == .service { SecureField("Client ID", text: $clientID) }
                    if auth != .off { SecureField(auth == .service ? "Client Secret" : "Access Token", text: $secret) }
                } header: {
                    Text("Cloudflare Access")
                } footer: {
                    Text("Credentials stay in this device’s Keychain and require a secure endpoint. Changing the endpoint clears them.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Sylphy")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            do {
                settings = try SylphySettings.load()
                switch settings.cloudflare {
                case let .service(id, value):
                    auth = .service
                    clientID = id
                    secret = value
                case let .token(value):
                    auth = .token
                    secret = value
                case nil: auth = .off
                }
            } catch { self.error = error.localizedDescription }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
            }
        }
    }

    private func clearCredentials() {
        settings.cloudflare = nil
        clientID = ""
        secret = ""
    }

    private func save() {
        do {
            settings.name = settings.name.trimmingCharacters(in: .whitespacesAndNewlines)
            settings.key = settings.key.trimmingCharacters(in: .whitespacesAndNewlines)
            settings.endpoint = settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            if settings.endpoint.isEmpty { auth = .off }
            let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            switch auth {
            case .off: settings.cloudflare = nil
            case .service:
                settings.cloudflare = .service(clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines), clientSecret: value)
            case .token: settings.cloudflare = .token(value)
            }
            try settings.save()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
#endif

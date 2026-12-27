// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// Ren'Py Phone Layout follows the player between devices through iCloud Keychain.
@MainActor
enum SyncedPreferences {
    private struct Saved: Codable, Equatable {
        var phoneLayout: [UInt32] = []
    }

    private static let account = "gamePreferences"
    private static let migratedKey = "gamePreferences.migrated"
    private static var saved = load()

    static func phoneLayout(appID: UInt32) -> Bool { saved.phoneLayout.contains(appID) }

    static func setPhoneLayout(_ enabled: Bool, appID: UInt32) {
        reload()
        saved.phoneLayout.removeAll { $0 == appID }
        if enabled { saved.phoneLayout.append(appID) }
        save()
    }

    /// Picks up changes made on another device (on returning to the foreground).
    static func reload() {
        let current = saved // Loads (and migrates) on first use.
        if let synced = SyncedKeychain.value(Saved.self, account: account), synced != current {
            saved = synced
            mirror(synced)
        }
    }

    private static func load() -> Saved {
        var saved = SyncedKeychain.value(Saved.self, account: account) ?? Saved()
        // Choices from before they synced join what other devices saved, once.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: migratedKey) {
            for (key, value) in defaults.dictionaryRepresentation() {
                if key.hasPrefix("renpyPhoneLayout."), value as? Bool == true,
                          let appID = UInt32(key.dropFirst(17)), !saved.phoneLayout.contains(appID) {
                    saved.phoneLayout.append(appID)
                }
            }
            SyncedKeychain.setValue(saved, account: account)
            defaults.set(true, forKey: migratedKey)
        }
        mirror(saved)
        return saved
    }

    private static func save() {
        SyncedKeychain.setValue(saved, account: account)
        mirror(saved)
    }

    private static func mirror(_ saved: Saved) {
        let defaults = UserDefaults.standard
        // `kirikiriEngine.<appid>` went with the engine choice; cleared here too.
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("renpyPhoneLayout.")
            || key.hasPrefix("kirikiriEngine.") {
            defaults.removeObject(forKey: key)
        }
        for appID in saved.phoneLayout { defaults.set(true, forKey: "renpyPhoneLayout.\(appID)") }
    }
}

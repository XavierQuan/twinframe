import Foundation

/// The app's folder in Application Support, and the settings of the app's earlier name.
///
/// The app was called DupEliminator before it was called Twinframe. A Mac that already has a DupEliminator
/// folder and no Twinframe folder keeps working on the old one, so that nothing has to be moved; everyone
/// else gets a Twinframe folder. The engine makes the same choice (`lab/dupelim/config.py`).
enum AppFolder {
    static let currentName = "Twinframe"
    static let legacyName = "DupEliminator"
    static let legacyBundleID = "local.dupeliminator.app"

    static let name: String = choose(in: applicationSupport, exists: { FileManager.default.fileExists(atPath: $0) })

    static var applicationSupport: String {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")).path
    }

    /// The folder name to use under `base`, given which folders exist there.
    static func choose(in base: String, exists: (String) -> Bool) -> String {
        let current = (base as NSString).appendingPathComponent(currentName)
        let legacy = (base as NSString).appendingPathComponent(legacyName)
        return !exists(current) && exists(legacy) ? legacyName : currentName
    }

    /// Once: the window layout, sort orders and other settings of the app's earlier bundle id are copied over
    /// when this one has none of its own yet. The old settings are left as they are.
    static func migrateSettings() {
        let defaults = UserDefaults.standard
        let marker = "migratedFromLegacyBundle"
        guard !defaults.bool(forKey: marker), Bundle.main.bundleIdentifier != legacyBundleID else { return }
        defaults.set(true, forKey: marker)
        guard let old = UserDefaults(suiteName: legacyBundleID)?.persistentDomain(forName: legacyBundleID), !old.isEmpty else { return }
        for (key, value) in old where defaults.object(forKey: key) == nil && !key.hasPrefix("NS") {
            defaults.set(value, forKey: key)
        }
    }
}

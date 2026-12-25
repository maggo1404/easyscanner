import Foundation
import Observation

/// UserDefaults as the settings screens read and write it: every change made
/// here redraws the rows that read, so conditions and summaries follow at once.
@Observable final class SettingsStore {
    private(set) var revision = 0

    func value(_ key: String) -> SettingValue? {
        _ = revision
        return SettingsCatalog.stored(key)
    }

    func set(_ key: String, _ value: SettingValue) {
        UserDefaults.standard.set(value.any, forKey: key)
        revision += 1
    }

    /// Something was stored past `set` (`SettingsCatalog.store`).
    func changed() {
        revision += 1
    }

    func holds(_ condition: SettingCondition?) -> Bool {
        _ = revision
        return condition?.holds() ?? true
    }

    var settings: AppSettings {
        _ = revision
        return AppSettings.load()
    }
}

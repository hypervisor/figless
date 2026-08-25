import Foundation
import FiglessCore
import FiglessProto

/// Maps a pressed key to the popup action it triggers.
///
/// The default table is Fig's, from `packages/autocomplete/src/fig.json`, with
/// one deliberate change noted below. Users override any of it with
/// `"autocomplete.keybindings.<key>": "<action>"` in settings.json, exactly as
/// they could in Fig.
public struct Keybindings {
    /// Actions that only make sense while suggestions are on screen. An action
    /// outside this set (currently only `hideAutocomplete`) is offered to the
    /// popup even when it is hidden.
    static let requiresVisible: Set<String> = [
        "insertSelected", "insertCommonPrefix", "insertCommonPrefixOrNavigateDown",
        "insertCommonPrefixOrInsertSelected", "insertSelectedAndExecute", "execute",
        "navigateUp", "navigateDown", "hideDescription", "showDescription",
        "toggleDescription", "toggleHistoryMode", "toggleFuzzySearch",
        "increaseSize", "decreaseSize",
        "selectSuggestion1", "selectSuggestion2", "selectSuggestion3",
        "selectSuggestion4", "selectSuggestion5", "selectSuggestion6",
        "selectSuggestion7", "selectSuggestion8", "selectSuggestion9",
        "selectSuggestion10",
    ]

    public static let defaults: [String: String] = [
        "enter": "insertSelected",
        // Fig bound Tab to `insertCommonPrefix`, which shakes the popup when
        // there is no shared prefix left to insert. `…OrInsertSelected` keeps
        // the prefix-extending behaviour a shell user expects and falls back to
        // accepting the highlighted suggestion instead of refusing.
        "tab": "insertCommonPrefixOrInsertSelected",
        "esc": "hideAutocomplete",
        "up": "navigateUp",
        "shift+tab": "navigateUp",
        "control+p": "navigateUp",
        "down": "navigateDown",
        "control+n": "navigateDown",
        "control+k": "toggleDescription",
        "control+r": "toggleHistoryMode",
        "command+1": "selectSuggestion1",
        "command+2": "selectSuggestion2",
        "command+3": "selectSuggestion3",
        "command+4": "selectSuggestion4",
        "command+5": "selectSuggestion5",
        "command+6": "selectSuggestion6",
        "command+7": "selectSuggestion7",
        "command+8": "selectSuggestion8",
        "command+9": "selectSuggestion9",
        "command+0": "selectSuggestion10",
    ]

    private static let settingsPrefix = "autocomplete.keybindings."

    /// The action for `key`, or nil when the key is not bound.
    ///
    /// A binding set to the empty string or "ignore" unbinds the key, which is
    /// how a user turns off, say, Enter-to-insert without losing the rest.
    public static func action(for key: String, settings: SettingsStore) -> String? {
        if let override = settings.string(settingsPrefix + key) {
            let trimmed = override.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "ignore" { return nil }
            return trimmed
        }
        return defaults[key]
    }

    public static func actionRequiresVisiblePopup(_ action: String) -> Bool {
        requiresVisible.contains(action)
    }

    /// Apple virtual key codes for the keys the shell can report, so the popup
    /// receives the same `KeyEvent` shape it did under Fig. `keypress.appleKeyCode`
    /// is read in `hooks/keypress.ts` for the only-show-on-tab setting.
    static let appleKeyCodes: [String: Int32] = [
        "enter": 36,
        "tab": 48,
        "shift+tab": 48,
        "esc": 53,
        "up": 126,
        "down": 125,
        "control+p": 35,
        "control+n": 45,
    ]

    static let modifiers: [String: [Fig_Modifiers]] = [
        "shift+tab": [.shift],
        "control+p": [.control],
        "control+n": [.control],
    ]

    public static func keyEvent(for key: String) -> Fig_KeyEvent {
        var event = Fig_KeyEvent()
        if let code = appleKeyCodes[key] { event.appleKeyCode = code }
        event.characters = key
        event.charactersIgnoringModifiers = key
        event.modifiers = modifiers[key] ?? []
        event.isRepeat = false
        return event
    }
}

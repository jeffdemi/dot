import Foundation

/// API keys kept in a plain file the person owns, read before the Keychain.
///
/// The Keychain ties a key to the exact build that saved it, so every rebuild
/// of a self-signed Dot has to ask for the key again. A key in
/// `~/.config/dictation/keys.json` (mode 600) is read by every build without a
/// prompt:
///
/// ```json
/// { "elevenlabs": "sk_…" }
/// ```
///
/// Keys are provider ids, as in Dot's config. A key here wins over one in the
/// Keychain. The file is never read under XCTest, so tests cannot see real keys.
public enum FileKeys {
    public static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/dictation/keys.json")
    }

    private static let underTest = NSClassFromString("XCTestCase") != nil

    /// The key of `providerID` in the file, if the file has a non-empty one.
    public static func key(for providerID: String) -> String? {
        all()[providerID]
    }

    /// Every key in the file, empty values dropped.
    public static func all() -> [String: String] {
        guard !underTest,
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var keys: [String: String] = [:]
        for (id, value) in object {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            keys[id] = text
        }
        return keys
    }
}

import Foundation

/// Hard denylist. If the foreground app (or an `open` target) is on this
/// list, screenshots are never taken/uploaded and input is never injected.
/// Checked before capture, after capture (frame discarded), and again
/// immediately before input injection.
enum Denylist {
    static let exactBundleIds: Set<String> = [
        // Photos / camera roll
        "com.apple.mobileslideshow",
        "com.apple.camera",
        // WeChat
        "com.tencent.xin",
        // Mail
        "com.apple.mobilemail",
        // Wallet / payments
        "com.apple.Passbook",
        "com.apple.wallet",
        // Passwords / keychain / authenticators
        "com.apple.Passwords",
        "com.apple.passwordmanager",
        "com.agilebits.onepassword-ios",
        "com.lastpass.ilastpass",
        "com.bitwarden.ios",
        "com.dashlane.dashlaneiphonefinal",
        "com.google.Authenticator",
        "com.microsoft.azureauthenticator",
        "com.authy.authy",
        // Settings (can change trust / developer settings)
        "com.apple.Preferences",
        // Phone / messages (private conversations)
        "com.apple.MobileSMS",
        "com.apple.mobilephone",
    ]

    /// Prefixes catch app extensions / variants of the above families.
    static let bundleIdPrefixes: [String] = [
        "com.apple.mobileslideshow.",
        "com.tencent.xin.",
        "com.apple.mobilemail.",
        "com.apple.Passbook.",
        "com.apple.Passwords.",
    ]

    static func isForbidden(_ bundleId: String?) -> Bool {
        guard let bundleId, !bundleId.isEmpty else {
            // Unknown foreground: fail closed. We never capture or inject
            // when we cannot tell what is on screen.
            return true
        }
        if exactBundleIds.contains(bundleId) { return true }
        return bundleIdPrefixes.contains { bundleId.hasPrefix($0) }
    }
}

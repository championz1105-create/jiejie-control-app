import Foundation

/// Hard control allowlist (user-set permission, 2026-12-30).
///
/// Control commands (tap / swipe / type / open) are only ever injected
/// while one of these apps is in the foreground, and `open` may only
/// target one of these apps. Every other app is view-only: screenshots
/// are allowed (unless it is on the Denylist, which cannot even be
/// viewed), but tap / swipe / type / open are refused with an explicit
/// reason. Unknown foreground fails closed for control.
///
/// Bundle ids verified 2026-12-30:
/// - Douyin (抖音) `com.ss.iphone.ugc.Aweme`
/// - X `com.atebits.Tweetie2`
/// - Xiaohongshu (小红书 / rednote) `com.xingin.discover`
/// - Home Screen (SpringBoard) `com.apple.springboard`
///
/// Exact matches only, on purpose: app extensions, share sheets and
/// in-app web views report different bundle ids and stay view-only.
enum Allowlist {
    static let douyin = "com.ss.iphone.ugc.Aweme"
    static let x = "com.atebits.Tweetie2"
    static let xiaohongshu = "com.xingin.discover"
    static let springboard = "com.apple.springboard"

    static let controllableBundleIds: Set<String> = [
        douyin,
        x,
        xiaohongshu,
        springboard,
    ]

    /// True only for the four controllable foreground apps.
    /// Nil / empty (unknown foreground) is never controllable.
    static func isControllable(_ bundleId: String?) -> Bool {
        guard let bundleId, !bundleId.isEmpty else { return false }
        return controllableBundleIds.contains(bundleId)
    }
}

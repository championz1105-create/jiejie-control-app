import Foundation

/// Hard control allowlist (user-set permission, 2026-12-30).
///
/// Screenshots and control commands (tap / swipe / type) are only
/// ever allowed while one of these apps is in the foreground, and
/// `open` may only target one of these apps (`open` itself may be
/// issued from any foreground). Every other app can neither be
/// viewed nor controlled; refusals carry an explicit reason.
/// Unknown foreground fails closed for both viewing and control.
///
/// Bundle ids verified 2026-12-30:
/// - Douyin (抖音) `com.ss.iphone.ugc.Aweme`
/// - X `com.atebits.Tweetie2`
/// - Xiaohongshu (小红书 / rednote) `com.xingin.discover`
/// - Muse `com.facebook.hatch`
/// - Home Screen (SpringBoard) `com.apple.springboard`
///
/// Exact matches only, on purpose: app extensions, share sheets and
/// in-app web views report different bundle ids and stay refused.
enum Allowlist {
    static let douyin = "com.ss.iphone.ugc.Aweme"
    static let x = "com.atebits.Tweetie2"
    static let xiaohongshu = "com.xingin.discover"
    static let muse = "com.facebook.hatch"
    static let springboard = "com.apple.springboard"

    static let controllableBundleIds: Set<String> = [
        douyin,
        x,
        xiaohongshu,
        muse,
        springboard,
    ]

    /// True only for the five controllable foreground apps.
    /// Nil / empty (unknown foreground) is never controllable.
    static func isControllable(_ bundleId: String?) -> Bool {
        guard let bundleId, !bundleId.isEmpty else { return false }
        return controllableBundleIds.contains(bundleId)
    }
}

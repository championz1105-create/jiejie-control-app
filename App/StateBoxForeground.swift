import Foundation

/// Foreground-app identification.
///
/// The developer-service stack (DeviceHub/idevice) cannot report which
/// app is in the foreground. Our existing Shortcuts heartbeat already
/// does: every 5s inside Douyin/X/Xiaohongshu and on Bark verify it
/// POSTs the current app name to our Cloudflare state box. This reads
/// that box back. It is the ONLY source for the allowlist/denylist
/// checks, so it fails closed: unconfigured, unreachable, stale or
/// unparseable all throw, and CommandExecutor then refuses.
///
/// Config: state-box base URL in UserDefaults (set in the UI), key in
/// the Keychain. Nothing is hardcoded; a fresh install knows nothing.
enum StateBoxForeground {
    static let urlDefaultsKey = "statebox-url"

    /// App display names (as Shortcuts Get Current App reports them)
    /// mapped to bundle ids for the apps that matter to the gates.
    /// Any other fresh name is returned as a sentinel that is on
    /// neither list, so both screenshots and control are refused.
    /// Names are given in Chinese and English: Shortcuts reports the
    /// display name in the phone's language, and this phone may be
    /// in either.
    private static let nameToBundleId: [String: String] = [
        "抖音": Allowlist.douyin,
        "Douyin": Allowlist.douyin,
        "X": Allowlist.x,
        "小红书": Allowlist.xiaohongshu,
        "rednote": Allowlist.xiaohongshu,
        "RedNote": Allowlist.xiaohongshu,
        "Xiaohongshu": Allowlist.xiaohongshu,
        "主屏幕": Allowlist.springboard,
        "Home Screen": Allowlist.springboard,
        "SpringBoard": Allowlist.springboard,
        // Forbidden families (must hit the Denylist).
        "微信": "com.tencent.xin",
        "照片": "com.apple.mobileslideshow",
        "相册": "com.apple.mobileslideshow",
        "相机": "com.apple.camera",
        "邮件": "com.apple.mobilemail",
        "钱包": "com.apple.Passbook",
        "设置": "com.apple.Preferences",
        "信息": "com.apple.MobileSMS",
        "电话": "com.apple.mobilephone",
        "密码": "com.apple.Passwords",
        // English names for the same forbidden families.
        "WeChat": "com.tencent.xin",
        "Photos": "com.apple.mobileslideshow",
        "Camera": "com.apple.camera",
        "Mail": "com.apple.mobilemail",
        "Wallet": "com.apple.Passbook",
        "Apple Wallet": "com.apple.Passbook",
        "Settings": "com.apple.Preferences",
        "Messages": "com.apple.MobileSMS",
        "Phone": "com.apple.mobilephone",
        "Passwords": "com.apple.Passwords",
    ]

    private static let codeToBundleId: [String: String] = [
        "douyin": Allowlist.douyin,
        "x": Allowlist.x,
        "xiaohongshu": Allowlist.xiaohongshu,
        "springboard": Allowlist.springboard,
        "home": Allowlist.springboard,
    ]

    // Short-lived verdict cache: the heartbeat only changes every ~5s,
    // so re-fetching the box several times a second (frame pusher +
    // tap path) adds latency without new evidence. A cached verdict is
    // reused for at most 0.7s and only while its underlying verify
    // timestamp is still inside the caller's freshness budget, so the
    // fail-closed budgets below are unchanged. After-capture frame
    // checks bypass the cache (allowCache=false) to catch a switch
    // that landed during encode.
    private struct CachedVerdict { let bundleId: String; let verifyAt: Date; let fetchedAt: Date }
    private static var cached: CachedVerdict?
    private static let cacheLock = NSLock()

    static func currentBundleId(maxAgeSeconds: Double,
                                allowCache: Bool = true) async throws -> String {
        if allowCache {
            cacheLock.lock(); let hit = cached; cacheLock.unlock()
            if let hit, Date().timeIntervalSince(hit.fetchedAt) <= 0.7,
               Date().timeIntervalSince(hit.verifyAt) <= maxAgeSeconds {
                return hit.bundleId
            }
        }
        guard let urlText = UserDefaults.standard.string(forKey: urlDefaultsKey),
              let base = URL(string: urlText.trimmingCharacters(in: .whitespaces)),
              base.scheme == "https",
              let keyData = KeychainStore.load(.stateBoxKey),
              let key = String(data: keyData, encoding: .utf8), !key.isEmpty
        else { throw CommandError.stateBoxUnconfigured }

        let stateURL = base.lastPathComponent == "state"
            ? base : base.appendingPathComponent("state")
        var request = URLRequest(url: stateURL)
        request.setValue(key, forHTTPHeaderField: "x-jiejie-key")
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw CommandError.stateBoxUnreachable
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw CommandError.stateBoxUnreachable }

        // Freshness: last verify timestamp must be within the budget.
        // Control passes a tight budget (heartbeat is 5s in the three
        // controllable apps); screenshots a looser one (Bark verify).
        guard let verifyAt = parseDate(obj["last_verify_at"]) else {
            throw CommandError.foregroundUnknown
        }
        let age = Date().timeIntervalSince(verifyAt)
        guard age <= maxAgeSeconds, age >= -60 else {
            throw CommandError.foregroundStale
        }

        let bundleId: String
        if let rawName = obj["last_verify_app"] as? String {
            let name = rawName.trimmingCharacters(in: .whitespaces)
            if name.isEmpty {
                // Empty current-app name = home screen (see null case).
                bundleId = Allowlist.springboard
            } else if let mapped = nameToBundleId[name] {
                bundleId = mapped
            } else if let mapped = nameToBundleId.first(where: {
                $0.key.lowercased() == name.lowercased()
            })?.value {
                bundleId = mapped
            } else {
                bundleId = "viewonly.unknown"
            }
        } else if obj.keys.contains("last_verify_app"),
                  obj["last_verify_app"] is NSNull {
            // Shortcuts Get Current App reports null on the home
            // screen (SpringBoard is not an app); the heartbeat keeps
            // posting fresh null verifies there. A FRESH null (age
            // checked above) is therefore SpringBoard. This does not
            // widen control: home taps still require a calibrated
            // Douyin/X/Xiaohongshu icon rect + fingerprint match, home
            // swipes are horizontal-mid-screen only, typing is refused.
            bundleId = Allowlist.springboard
        } else if let code = obj["app"] as? String,
                  let mapped = codeToBundleId[code] {
            bundleId = mapped
        } else {
            throw CommandError.foregroundUnknown
        }
        cacheLock.lock()
        cached = CachedVerdict(bundleId: bundleId, verifyAt: verifyAt, fetchedAt: Date())
        cacheLock.unlock()
        return bundleId
    }

    /// 查岗刷新: if the signal is stale, poll the box briefly for the
    /// next 5s heartbeat instead of refusing immediately. Only a
    /// genuinely fresh signal returns; timeout still fails closed.
    /// Unconfigured / unreachable / forbidden-name results are not
    /// retried into a pass: stale is the only retryable failure, and
    /// every poll re-checks the full freshness budget.
    static func waitForFresh(maxAgeSeconds: Double,
                             timeoutSeconds: Double = 6) async throws -> String {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while true {
            do {
                return try await currentBundleId(maxAgeSeconds: maxAgeSeconds)
            } catch CommandError.foregroundStale {
                if Date() >= deadline { throw CommandError.foregroundStale }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private static func parseDate(_ value: Any?) -> Date? {
        if let number = value as? Double {
            // Seconds or milliseconds since epoch.
            return Date(timeIntervalSince1970: number > 1e12 ? number / 1000 : number)
        }
        if let text = value as? String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: text) { return date }
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: text)
        }
        return nil
    }
}

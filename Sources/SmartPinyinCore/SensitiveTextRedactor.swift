import Foundation

/// Multi-layer privacy & sensitive-information filter ensuring passwords, OTP codes,
/// API keys, tokens, private keys, and personal IDs are NEVER captured into IME context.
public enum SensitiveTextRedactor {

    /// Applications whose windows must NEVER be inspected via Accessibility API.
    public static let blockedBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.systempreferences",
        "com.apple.Preferences",
        "com.apple.SecurityAgent",
        "com.apple.loginwindow",
        "com.apple.ScreenSaver.Engine",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc",
        "in.sinew.Enpass-Desktop",
        "com.authy.desktop",
    ]

    /// Keywords indicating an Accessibility element is a sensitive/secret field.
    private static let sensitiveFieldKeywords: [String] = [
        "password", "passwd", "passcode", "secret", "api key", "apikey", "api_key",
        "access key", "private key", "auth code", "otp", "2fa", "verification code",
        "pin code", "cvv", "cvc", "credit card", "card number", "master key",
        "密码", "口令", "验证码", "动态码", "安全码", "支付密码", "交易密码",
        "银行卡", "身份证", "私钥", "密钥", "通行密钥",
    ]

    /// UI chrome labels that add noise rather than conversational context.
    private static let uiChromeNoise: Set<String> = [
        "发送", "Send", "搜索", "Search", "取消", "Cancel", "确定", "确认", "OK",
        "表情", "文件", "图片", "截图", "语音", "视频", "通话", "更多", "设置",
        "消息", "联系人", "工作台", "文档", "日历", "云盘", "会议", "任务",
        "置顶", "免打扰", "已读", "未读", "回复", "转发", "撤回", "复制", "删除",
        "输入消息", "按 Enter 发送", "Type a message", "Message",
        "Title Unavailable | Site Unreachable", "Title Unavailable", "Site Unreachable",
        "飞书 - 登录",
    ]

    // Precompiled regex rules for high-speed redaction
    private static let pemKeyRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        options: [.caseInsensitive]
    )
    private static let apiTokenRegex = try! NSRegularExpression(
        pattern: #"(?:sk-[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9\-]{12,}|Bearer\s+[A-Za-z0-9._\-]{16,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,})"#,
        options: []
    )
    private static let keyValueSecretRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:password|passwd|pwd|passcode|secret|token|api[_\-]?key|access[_\-]?key|private[_\-]?key|密码|口令|密钥|私钥)\s*[:：=是为]\s*[^\s,，;；。！？!?"'”’()（）\[\]【】]+"#,
        options: []
    )
    private static let otpClauseRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:验证码|动态码|校验码|安全码|verification\s*code|otp|passcode)[^\n。！？!?]{0,12}(?<!\d)\d{4,8}(?!\d)"#,
        options: []
    )
    private static let otpPrefixDigitsRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)\d{4,8}(?!\d)[^\n。！？!?]{0,10}(?:验证码|动态码|校验码|verification\s*code|otp)"#,
        options: [.caseInsensitive]
    )
    private static let idOrBankCardRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)(?:\d{17}[\dXx]|\d{16,19})(?!\d)"#,
        options: []
    )
    private static let longHexSecretRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])[0-9a-fA-F]{32,}(?![A-Za-z0-9])"#,
        options: []
    )
    private static let timestampOnlyRegex = try! NSRegularExpression(
        pattern: #"^(?:\d{1,2}:\d{2}(?::\d{2})?|\d{4}[-/年]\d{1,2}[-/月]\d{1,2}日?|\d{1,2}[-/月]\d{1,2}日?|(?:今天|昨天|前天|星期[一二三四五六日天]|周[一二三四五六日天])\s*\d{0,2}:?\d{0,2}|[0-9]+\+?)$"#,
        options: []
    )
    /// Replace Markdown links `[Title](https://...)` with just `Title` so long URLs never bloat LLM context.
    private static let markdownLinkRegex = try! NSRegularExpression(
        pattern: #"\[([^\]]{1,80})\]\((?:https?|ftp|file|obsidian|lark|feishu)://[^)\s]+\)"#,
        options: [.caseInsensitive]
    )
    /// Strip raw URLs (`https://...`) that dilute semantic context and burn KV cache budget.
    private static let bareURLRegex = try! NSRegularExpression(
        pattern: #"(?:https?|ftp)://[^\s\)\]>\"'”’，。；！？]+"#,
        options: [.caseInsensitive]
    )

    /// Strip low-value URL/Markdown-link noise while preserving readable link anchor titles and whitespace boundaries.
    private static func stripURLNoise(_ input: String) -> String {
        var out = input
        let mdRange = NSRange(out.startIndex..., in: out)
        out = markdownLinkRegex.stringByReplacingMatches(in: out, range: mdRange, withTemplate: "$1")
        let urlRange = NSRange(out.startIndex..., in: out)
        out = bareURLRegex.stringByReplacingMatches(in: out, range: urlRange, withTemplate: "")
        return out
    }

    public static func isBlockedApplication(bundleId: String?) -> Bool {
        guard let id = bundleId?.lowercased(), !id.isEmpty else { return false }
        if blockedBundleIDs.contains(where: { $0.lowercased() == id }) {
            return true
        }
        return id.contains("1password") || id.contains("bitwarden") || id.contains("keepass")
            || id.contains("keychain") || id.contains("lastpass") || id.contains("dashlane")
    }

    public static func isSensitiveElement(
        role: String?,
        subrole: String?,
        title: String?,
        description: String?,
        placeholder: String?
    ) -> Bool {
        let r = (role ?? "").lowercased()
        let sr = (subrole ?? "").lowercased()
        if r == "axsecuretextfield" || sr == "axsecuretextfield" || sr.contains("secure") || sr.contains("password") {
            return true
        }
        let combined = [title, description, placeholder]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !combined.isEmpty else { return false }
        return sensitiveFieldKeywords.contains { combined.contains($0) }
    }

    /// Returns `true` if a short extracted label is pure UI chrome/timestamp rather than real content.
    public static func isNoiseSnippet(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 2 { return true }
        if uiChromeNoise.contains(trimmed) { return true }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if timestampOnlyRegex.firstMatch(in: trimmed, range: range) != nil {
            return true
        }
        return false
    }

    /// Scrub sensitive tokens, passwords, OTP codes, and IDs from a text snippet.
    /// Returns `nil` if the entire snippet is a private key or becomes empty/useless after scrubbing.
    public static func redact(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        if pemKeyRegex.firstMatch(in: trimmed, range: fullRange) != nil {
            return nil
        }

        var text = trimmed
        for regex in [otpClauseRegex, otpPrefixDigitsRegex, apiTokenRegex, keyValueSecretRegex, idOrBankCardRegex, longHexSecretRegex] {
            let r = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: r, withTemplate: "")
        }
        text = stripURLNoise(text)

        // Collapse redundant whitespace left after redaction
        text = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,，;；:：|-"))

        return text.count >= 2 ? text : nil
    }

    /// Scrub sensitive tokens/secrets from cursor-prefix text while strictly preserving trailing
    /// whitespace/newline/punctuation boundaries (e.g. `"使用 "` stays `"使用 "`, `"Swift "` stays `"Swift "`!)
    /// so Chinese↔English auto-spacing never inserts a duplicate space when one already exists.
    public static func redactPreservingBoundary(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }

        let fullRange = NSRange(raw.startIndex..., in: raw)
        if pemKeyRegex.firstMatch(in: raw, range: fullRange) != nil {
            return ""
        }

        // Preserve exact leading/trailing whitespace boundaries around cursor text
        let leadingSpace = (raw.first == " " || raw.first == "\u{00A0}") ? " " : ""
        let trailingWSCount = raw.reversed().prefix(while: { $0.isWhitespace || $0.isNewline || $0 == "\u{00A0}" }).count
        let trailingWS = trailingWSCount > 0 ? String(raw.suffix(trailingWSCount)) : ""

        var text = raw
        for regex in [otpClauseRegex, otpPrefixDigitsRegex, apiTokenRegex, keyValueSecretRegex, idOrBankCardRegex, longHexSecretRegex] {
            let r = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: r, withTemplate: "")
        }
        text = stripURLNoise(text)

        // If the original prefix ended with whitespace, make sure the scrubbed prefix still ends with a space/newline
        if !trailingWS.isEmpty {
            let trimmedBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedBody.isEmpty {
                return trailingWS.contains("\n") ? "\n" : " "
            }
            return leadingSpace + trimmedBody + (trailingWS.contains("\n") ? "\n" : " ")
        }
        return text
    }
}

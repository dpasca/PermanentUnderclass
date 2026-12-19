import Foundation

/// Removes credential-shaped text before anything is displayed or logged.
public enum SecretRedactor {
    private static let patterns: [NSRegularExpression] = [
        // OpenAI-style keys (sk-..., sk-proj-..., sk-svcacct-...).
        try! NSRegularExpression(pattern: "sk-[A-Za-z0-9_\\-]{6,}"),
        // Google API keys.
        try! NSRegularExpression(pattern: "AIza[0-9A-Za-z_\\-]{20,}"),
        // Bearer tokens in headers or messages.
        try! NSRegularExpression(pattern: "(?i)bearer\\s+[A-Za-z0-9._\\-]+"),
        // key=... query parameters.
        try! NSRegularExpression(pattern: "(?i)(api[_-]?key|key|token)=([^&\\s]+)")
    ]

    public static func redact(_ text: String) -> String {
        var result = text
        for pattern in patterns {
            let range = NSRange(result.startIndex..., in: result)
            result = pattern.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: "[redacted]"
            )
        }
        return result
    }
}

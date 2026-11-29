import Darwin
import Foundation

public enum ClaudeUsageWindowParsing {
    public static func utilizationWindow(_ value: Any?) -> ClaudeUsageWindow? {
        self.window(value, percentKey: "utilization", resetKey: "resets_at")
    }

    public static func nativeWindow(_ value: Any?) -> ClaudeUsageWindow? {
        self.window(value, percentKey: "usedPercent", resetKey: "resetAt")
    }

    public static func weeklyScopedFableWindow(in object: [String: Any]) -> ClaudeUsageWindow? {
        guard let limits = object["limits"] as? [Any] else { return nil }
        let entries = limits.compactMap { $0 as? [String: Any] }.filter { $0["kind"] as? String == "weekly_scoped" }
        let fableWindows = entries.compactMap { entry -> ClaudeUsageWindow? in
            guard let scope = entry["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  let displayName = model["display_name"] as? String,
                  displayName.range(of: "fable", options: .caseInsensitive) != nil else { return nil }
            return self.window(entry, percentKey: "percent", resetKey: "resets_at")
        }
        if let fable = fableWindows.first { return fable }
        guard entries.count == 1, let only = entries.first else { return nil }
        return self.window(only, percentKey: "percent", resetKey: "resets_at")
    }

    public static func date(_ value: Any?) -> Date? {
        if let number = self.number(value) { return Date(timeIntervalSince1970: number) }
        guard let text = value as? String else { return nil }
        if let dot = text.firstIndex(of: ".") {
            var end = text.index(after: dot)
            var digits = ""
            while end < text.endIndex, text[end].isNumber {
                digits.append(text[end])
                end = text.index(after: end)
            }
            if !digits.isEmpty {
                let baseText = String(text[..<dot]) + String(text[end...])
                if let base = ISO8601DateFormatter().date(from: baseText) {
                    let precision = String(digits.prefix(9))
                    if let numerator = Double(precision) {
                        let fraction = numerator / pow(10.0, Double(precision.count))
                        return base.addingTimeInterval(fraction)
                    }
                }
            }
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func window(_ value: Any?, percentKey: String, resetKey: String) -> ClaudeUsageWindow? {
        guard let fields = value as? [String: Any], let used = self.number(fields[percentKey]),
              (0...100).contains(used) else { return nil }
        return ClaudeUsageWindow(usedPercentage: used, resetsAt: self.date(fields[resetKey]))
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
}

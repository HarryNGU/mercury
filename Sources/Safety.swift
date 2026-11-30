import Foundation

// Checks every brain's hands go through, public and private builds alike: Mercury never types a password, login
// code, card or bank details, and never presses a button that pays, buys, subscribes or moves money. Those steps
// stay the person's.

enum Safety {
    static let moneyNo = "Mercury doesn't move money, buy, subscribe or pay yet: that's switched off on purpose. Don't try another way. Get everything ready and tell the user to finish it themselves."
    static let moneyLabel = #"\b(pay|pay now|(make|submit|confirm) (a )?payment|transfer|send money|buy|buy now|purchase|checkout|check out|place order|subscribe|start (free )?trial|confirm (payment|transfer|purchase|order)|withdraw|top up|add funds)\b"#

    static func isMoneyLabel(_ label: String) -> Bool {
        label.lowercased().range(of: moneyLabel, options: .regularExpression) != nil
    }

    /// Why `text` must not be typed, sent or opened (a card number, a password, a login code, bank details), or nil.
    static func looksSecret(_ text: String, strict: Bool) -> String? {
        // Invisible characters slipped between digits would otherwise hide a card number.
        let invisible = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}\u{00AD}")
        let s = String(String.UnicodeScalarView(text.unicodeScalars.filter { !invisible.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        // A card number: 13 to 19 digits (spaces or dashes allowed) that pass the Luhn check.
        if let r = try? NSRegularExpression(pattern: #"(?<!\d)(?:\d[ \-]?){12,18}\d(?!\d)"#) {
            for m in r.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                let digits = (s as NSString).substring(with: m.range).filter(\.isNumber)
                if (13...19).contains(digits.count), luhn(digits) { return "card numbers" }
            }
        }
        let lower = s.lowercased()
        if lower.range(of: #"\b(cvv|cvc|cvv2|security code)\b\D{0,12}\d{3,4}\b"#, options: .regularExpression) != nil { return "card security codes" }
        if lower.range(of: #"\b(password|passwd|passcode|pin|one[ \-]?time code|verification code|login code|otp|2fa code|auth(entication)? code)\b\s*(is|:|=)\s*\S+"#, options: .regularExpression) != nil {
            return "passwords or login codes"
        }
        if lower.range(of: #"\bbsb\b\D{0,6}\d{3}[ \-]?\d{3}"#, options: .regularExpression) != nil { return "bank account details" }
        if lower.range(of: #"\b(account (number|no\.?)|acct)\b\D{0,6}\d{6,10}\b"#, options: .regularExpression) != nil { return "bank account details" }
        if strict, s.range(of: #"^[A-Za-z]?-?\d{6,8}$"#, options: .regularExpression) != nil { return "login codes" }
        if strict, s.range(of: #"^\d{3}[ \-]\d{3}$"#, options: .regularExpression) != nil { return "login codes" }
        return nil
    }

    static func luhn(_ digits: String) -> Bool {
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            guard var d = ch.wholeNumberValue else { return false }
            if i % 2 == 1 { d *= 2; if d > 9 { d -= 9 } }
            sum += d
        }
        return sum % 10 == 0
    }

    /// Buttons that send, post, pay, book or delete: tapping one always asks first, whatever the person chose.
    /// Kept in step with the phone's own list (PhoneAgent.RISKY in the Android app), plus a few more.
    static let riskyWords = #"\b(send|sent|post|share|pay|payment|buy|purchase|order|checkout|book|reserve|call|dial|delete|remove|erase|uninstall|trash|transfer|confirm|submit|publish|place|subscribe|gửi|xoá|xóa|mua|thanh toán|đặt)\b"#

    static func isRiskyLabel(_ label: String) -> Bool {
        label.lowercased().range(of: riskyWords, options: .regularExpression) != nil
    }
}

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import UserNotifications

enum RequestError: LocalizedError {
    case invalidURL
    case invalidResponse
    case missingSession
    case server(statusCode: Int, detail: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The server URL is invalid."
        case .invalidResponse:
            return "The server did not return a valid HTTP response."
        case .missingSession:
            return "The current account session is missing."
        case let .server(_, detail):
            return detail
        }
    }
}

extension UNAuthorizationStatus {
    var displayText: String {
        switch self {
        case .notDetermined:
            return "Not requested"
        case .denied:
            return "Denied"
        case .authorized:
            return "Enabled"
        case .provisional:
            return "Enabled"
        case .ephemeral:
            return "Enabled"
        @unknown default:
            return "Unknown"
        }
    }
}

struct LoginRequest: Encodable {
    let email: String
    let password: String
}

struct PasswordResetRequest: Encodable {
    let email: String
}

struct DeviceRegistrationRequest: Encodable {
    let device_id: String
    let device_name: String
    let apns_token: String
    let apns_environment: String
    let platform: String
    let notification_sound: String
    /// This app keeps its badge up to date, so the server may send badge numbers.
    var badges = true
}

struct MarkSeenRequest: Encodable {
    /// Only these; every unread notification when nil (left out of the JSON).
    var notification_ids: [String]? = nil
}

struct MarkSeenResponse: Decodable {
    let marked: Int
    let unread_count: Int
    let badge: Int?
}

struct DeviceCriticalRequest: Encodable {
    let device_id: String
    let critical_alerts: Bool
    let critical_volume: Double
}

struct TestNotifyRequest: Encodable {
    let title: String
    let message: String
    let priority: Int
}

struct TestNotifyResponse: Decodable {
    let status: String
}

struct DeviceSoundRequest: Encodable {
    let device_id: String
    let notification_sound: String
}

struct CreateAPIKeyRequest: Encodable {
    let label: String
}

struct DeleteAPIKeyRequest: Encodable {
    let key_id: String
}

struct ChangeEmailRequest: Encodable {
    let new_email: String
    let password: String
}

struct ChangePasswordRequest: Encodable {
    let current_password: String
    let new_password: String
}

struct DeleteAccountRequest: Encodable {
    let password: String
}

struct LoginResponse: Decodable {
    let account: AccountResponse
    let session: SessionResponse
}

struct AuthMeResponse: Decodable {
    let account: AccountResponse
}

struct AccountResponse: Decodable {
    let account_id: String
    let email: String
    let email_verified: Bool
    let display_name: String?
}

struct DisplayNameRequest: Encodable {
    let display_name: String
}

struct SessionResponse: Decodable {
    let session_token: String
}

struct DeviceRegistrationResponse: Decodable {
    let device: RegisteredDevice
}

struct RegisteredDevice: Decodable {
    let device_id: String
    let device_name: String
    let notification_sound: String?
}

struct AccountDevicesResponse: Decodable {
    let devices: [AccountDevice]
}

struct AccountDevice: Decodable, Identifiable {
    let device_id: String
    let device_name: String
    let platform: String
    let last_ip_address: String
    let last_seen: String

    var id: String { device_id }

    var formattedLastSeen: String {
        guard let date = Self.parser.date(from: last_seen) else {
            return last_seen
        }
        return Self.formatter.string(from: date)
    }

    private static let parser = ISO8601DateFormatter()
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

struct APIKeysResponse: Decodable {
    let api_keys: [ManagedAPIKey]
}

struct ManagedAPIKey: Decodable, Identifiable {
    let key_id: String
    let label: String
    let api_key: String
    let created_at: String?
    let last_used_at: String?

    var id: String { key_id }
}

struct CreateAPIKeyResponse: Decodable {
    let api_key: ManagedAPIKey
}

struct DeleteAPIKeysResponse: Decodable {
    let deleted: Bool
    let deleted_count: Int?
}

struct SignOutDevicesResponse: Decodable {
    let signed_out: Bool
    let deleted_devices: Int?
    let deleted_sessions: Int?
}

struct PasswordChangedResponse: Decodable {
    let password_changed: Bool
}

struct NotificationsResponse: Decodable {
    let notifications: [AccountNotification]
}

struct AccountNotification: Decodable, Identifiable {
    let notification_id: String
    let title: String
    let message: String
    let created_at: String
    let email: Bool
    let html: String?
    /// False until the notification list has been opened on any device.
    var seen: Bool
    /// -2 to 2; missing from servers before priorities (normal).
    var priority: Int?

    var id: String { notification_id }

    /// "Critical", "Time-Sensitive", "Low", "Lowest", or nil for normal.
    var priorityName: String? {
        switch priority ?? 0 {
        case 2: "Critical"
        case 1: "Time-Sensitive"
        case -1: "Low"
        case -2: "Lowest"
        default: nil
        }
    }

    var isEmailNotification: Bool { email }

    var displayTitle: String {
        guard isEmailNotification else {
            return title
        }
        var displayTitle = title
        if let addressRange = emailAddressBlockRange {
            displayTitle.removeSubrange(addressRange)
        }
        return Self.normalizedEmailHeaderText(displayTitle)
    }

    var emailSenderName: String {
        guard let addressRange = emailAddressBlockRange else {
            return Self.normalizedEmailHeaderText(title.components(separatedBy: ":").first ?? title)
        }
        let name = Self.normalizedEmailHeaderText(String(title[..<addressRange.lowerBound]))
        return name.isEmpty ? emailSenderAddress : name
    }

    var emailSenderAddress: String {
        guard let addressRange = emailAddressBlockRange else {
            return ""
        }
        let addressStart = title.index(after: addressRange.lowerBound)
        let addressEnd = title.index(before: addressRange.upperBound)
        return String(title[addressStart..<addressEnd])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var emailSubject: String {
        guard let colonIndex = title.firstIndex(of: ":") else {
            return title
        }
        let subject = title[title.index(after: colonIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return subject.isEmpty ? title : subject
    }

    var emailHTML: String {
        html ?? message
    }

    /// The email as a whole web page.
    var emailDocument: String {
        let trimmedHTML = emailHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercasedHTML = trimmedHTML.lowercased()
        if lowercasedHTML.contains("<html") || lowercasedHTML.contains("<!doctype html") {
            return trimmedHTML
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
        <style>
        html {
            -webkit-text-size-adjust: 100%;
            background: transparent;
        }
        body {
            margin: 16px;
            overflow-wrap: anywhere;
            background: transparent;
            color: CanvasText;
            font: -apple-system-body;
        }
        img, video, iframe {
            max-width: 100%;
            height: auto;
        }
        table {
            max-width: 100%;
        }
        pre {
            white-space: pre-wrap;
        }
        </style>
        </head>
        <body>
        \(trimmedHTML)
        </body>
        </html>
        """
    }

    private var emailAddressBlockRange: Range<String.Index>? {
        guard
            let start = title.firstIndex(of: "<"),
            let end = title[start...].firstIndex(of: ">")
        else {
            return nil
        }
        return start..<title.index(after: end)
    }

    var formattedDate: String {
        guard let date = Self.parser.date(from: created_at) else {
            return created_at
        }
        return Self.formatter.string(from: date)
    }

    var parsedMessage: ParsedNotificationMessage {
        Self.parseMessage(message)
    }

    var messageLinks: [NotificationLink] {
        parsedMessage.links
    }

    var renderedMessage: AttributedString {
        #if os(macOS)
        (try? AttributedString(parsedMessage.attributedText, including: \.appKit)) ?? AttributedString(message)
        #else
        (try? AttributedString(parsedMessage.attributedText, including: \.uiKit)) ?? AttributedString(message)
        #endif
    }

    var accessibilityMessage: String {
        parsedMessage.accessibilityText
    }

    var plainTextForCopy: String {
        [title, message, Self.htmlSafeDateText(formattedDate)].joined(separator: "\n")
    }

    var richHTMLForCopy: String {
        """
        <div>
        <p><strong>\(Self.escapeHTML(title))</strong></p>
        <p>\(parsedMessage.htmlText)</p>
        <p>\(Self.escapeHTML(Self.htmlSafeDateText(formattedDate)))</p>
        </div>
        """
    }

    enum CodingKeys: String, CodingKey {
        case notification_id
        case title
        case message
        case created_at
        case email
        case html
        case seen
        case priority
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notification_id = try container.decode(String.self, forKey: .notification_id)
        title = try container.decode(String.self, forKey: .title)
        message = try container.decode(String.self, forKey: .message)
        created_at = try container.decode(String.self, forKey: .created_at)
        email = try container.decodeIfPresent(Bool.self, forKey: .email) ?? false
        html = try container.decodeIfPresent(String.self, forKey: .html)
        seen = try container.decodeIfPresent(Bool.self, forKey: .seen) ?? true
        priority = try container.decodeIfPresent(Int.self, forKey: .priority)
    }

    private static let parser = ISO8601DateFormatter()
    private static let linkDetector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let customLinkDetector = try! NSRegularExpression(
        pattern: #"\b[A-Za-z][A-Za-z0-9+\-.]*:[^\s<>()]+"#
    )
    private static let markdownLinkDetector = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(([^)]+)\)"#
    )
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
    private static let hexDigits = CharacterSet(charactersIn: "0123456789ABCDEFabcdef")
    private static let markdownURLAllowedCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?[]@!$&'()*+,;=")

    private static func normalizedLink(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}>\"'"))
        return URL(string: trimmed)
    }

    private static func normalizedMarkdownLink(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}>\"'"))
        return URL(string: percentEncodedMarkdownURL(trimmed))
    }

    private static func percentEncodedMarkdownURL(_ text: String) -> String {
        var encoded = ""
        var index = text.unicodeScalars.startIndex

        while index < text.unicodeScalars.endIndex {
            let scalar = text.unicodeScalars[index]
            if scalar == "%", let percentEncodedRange = validPercentEncodedRange(in: text.unicodeScalars, startingAt: index) {
                encoded += String(text.unicodeScalars[percentEncodedRange])
                index = percentEncodedRange.upperBound
            } else if markdownURLAllowedCharacters.contains(scalar) {
                encoded.unicodeScalars.append(scalar)
                index = text.unicodeScalars.index(after: index)
            } else {
                for byte in String(scalar).utf8 {
                    encoded += String(format: "%%%02X", byte)
                }
                index = text.unicodeScalars.index(after: index)
            }
        }

        return encoded
    }

    private static func validPercentEncodedRange(
        in scalars: String.UnicodeScalarView,
        startingAt index: String.UnicodeScalarView.Index
    ) -> Range<String.UnicodeScalarView.Index>? {
        let firstHexIndex = scalars.index(after: index)
        guard firstHexIndex < scalars.endIndex else {
            return nil
        }

        let secondHexIndex = scalars.index(after: firstHexIndex)
        guard secondHexIndex < scalars.endIndex else {
            return nil
        }

        guard hexDigits.contains(scalars[firstHexIndex]), hexDigits.contains(scalars[secondHexIndex]) else {
            return nil
        }

        return index..<scalars.index(after: secondHexIndex)
    }

    private static func parseMessage(_ message: String) -> ParsedNotificationMessage {
        let attributedText = NSMutableAttributedString()
        var accessibilityText = ""
        var htmlText = ""
        var links: [NotificationLink] = []
        var linkIndex = 0

        func appendPlainText(_ text: String) {
            guard !text.isEmpty else {
                return
            }
            let parsedPlainText = parsePlainTextSegment(text, linkIndex: &linkIndex)
            attributedText.append(parsedPlainText.attributedText)
            accessibilityText += parsedPlainText.accessibilityText
            htmlText += parsedPlainText.htmlText
            links.append(contentsOf: parsedPlainText.links)
        }

        let fullRange = NSRange(message.startIndex..<message.endIndex, in: message)
        let markdownMatches = markdownLinkDetector.matches(in: message, options: [], range: fullRange)
        var currentLocation = message.startIndex

        for match in markdownMatches {
            guard
                let fullMatchRange = Range(match.range, in: message),
                let titleRange = Range(match.range(at: 1), in: message),
                let urlRange = Range(match.range(at: 2), in: message)
            else {
                continue
            }

            appendPlainText(String(message[currentLocation..<fullMatchRange.lowerBound]))

            let linkTitle = String(message[titleRange])
            let rawURL = String(message[urlRange])
            if let url = normalizedMarkdownLink(from: rawURL) {
                let link = NotificationLink(
                    id: "link-\(linkIndex)",
                    displayText: linkTitle,
                    url: url
                )
                attributedText.append(link.attributedText)
                accessibilityText += link.accessibilityText
                htmlText += "<a href=\"\(escapeHTML(url.absoluteString))\">\(escapeHTML(linkTitle))</a>"
                links.append(link)
                linkIndex += 1
            } else {
                appendPlainText(String(message[fullMatchRange]))
            }

            currentLocation = fullMatchRange.upperBound
        }

        appendPlainText(String(message[currentLocation...]))

        return ParsedNotificationMessage(
            attributedText: attributedText.copy() as! NSAttributedString,
            accessibilityText: accessibilityText,
            htmlText: htmlText,
            links: links
        )
    }

    private static func parsePlainTextSegment(_ text: String, linkIndex: inout Int) -> ParsedNotificationMessage {
        let attributedText = NSMutableAttributedString()
        var accessibilityText = ""
        var htmlText = ""
        var links: [NotificationLink] = []

        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let rawLinkMatches = (
            linkDetector.matches(in: text, options: [], range: nsRange).map(\.range) +
            customLinkDetector.matches(in: text, options: [], range: nsRange).map(\.range)
        )
        let normalizedMatches = normalizedLinkMatches(in: text, ranges: rawLinkMatches)

        var currentLocation = text.startIndex
        for match in normalizedMatches {
            guard let matchRange = Range(match.range, in: text) else {
                continue
            }

            let leadingText = String(text[currentLocation..<matchRange.lowerBound])
            if !leadingText.isEmpty {
                attributedText.append(NSAttributedString(string: leadingText))
                accessibilityText += leadingText
                htmlText += escapeHTML(leadingText).replacingOccurrences(of: "\n", with: "<br>")
            }

            let link = NotificationLink(
                id: "link-\(linkIndex)",
                displayText: match.text,
                url: match.url
            )
            attributedText.append(link.attributedText)
            accessibilityText += link.accessibilityText
            htmlText += "<a href=\"\(escapeHTML(match.url.absoluteString))\">\(escapeHTML(match.text))</a>"
            links.append(link)
            linkIndex += 1

            currentLocation = matchRange.upperBound
        }

        let trailingText = String(text[currentLocation...])
        if !trailingText.isEmpty {
            attributedText.append(NSAttributedString(string: trailingText))
            accessibilityText += trailingText
            htmlText += escapeHTML(trailingText).replacingOccurrences(of: "\n", with: "<br>")
        }

        return ParsedNotificationMessage(
            attributedText: attributedText.copy() as! NSAttributedString,
            accessibilityText: accessibilityText,
            htmlText: htmlText,
            links: links
        )
    }

    private static func normalizedLinkMatches(in text: String, ranges: [NSRange]) -> [NormalizedLinkMatch] {
        var matches: [NormalizedLinkMatch] = []
        var occupiedRanges: [NSRange] = []

        for range in ranges.sorted(by: { $0.location < $1.location }) {
            guard let stringRange = Range(range, in: text) else {
                continue
            }
            let rawText = String(text[stringRange])
            let trimmed = rawText.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}>\"'"))
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
                continue
            }

            let adjustedRange = NSRange(location: range.location, length: (trimmed as NSString).length)
            guard !occupiedRanges.contains(where: { NSIntersectionRange($0, adjustedRange).length > 0 }) else {
                continue
            }

            occupiedRanges.append(adjustedRange)
            matches.append(
                NormalizedLinkMatch(
                    range: adjustedRange,
                    text: trimmed,
                    url: url
                )
            )
        }

        return matches
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func htmlSafeDateText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static func normalizedEmailHeaderText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "  ", with: " ")
            .replacingOccurrences(of: " :", with: ":")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ParsedNotificationMessage {
    let attributedText: NSAttributedString
    let accessibilityText: String
    let htmlText: String
    let links: [NotificationLink]
}

struct NotificationLink: Identifiable, Hashable {
    let id: String
    let displayText: String
    let url: URL

    var accessibilityText: String {
        "Link: \(displayText)"
    }

    var linkSelectionTitle: String {
        "Link: \(displayText)"
    }

    #if os(macOS)
    private static let linkColor = NSColor.linkColor
    #else
    private static let linkColor = UIColor.link
    #endif

    var attributedText: NSAttributedString {
        NSAttributedString(
            string: displayText,
            attributes: [
                .link: url,
                .foregroundColor: Self.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
        )
    }
}

private struct NormalizedLinkMatch {
    let range: NSRange
    let text: String
    let url: URL
}

struct EmptyResponse: Decodable {}

struct AcceptedResponse: Decodable {
    let accepted: Bool
}

struct HealthResponse: Decodable {
    let status: String
}

struct ClearNotificationsResponse: Decodable {
    let deleted_count: Int
}

struct ServerErrorResponse: Decodable {
    let detail: ServerErrorDetail

    var detailText: String {
        switch detail {
        case let .text(text):
            return text
        case let .object(object):
            return object.message ?? "Server error"
        }
    }
}

enum ServerErrorDetail: Decodable {
    case text(String)
    case object(ServerErrorObject)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else {
            self = .object(try container.decode(ServerErrorObject.self))
        }
    }
}

struct ServerErrorObject: Decodable {
    let message: String?
}

struct SoundOption: Identifiable, Hashable {
    let id: String
    let title: String
}

struct PendingSoundImport: Identifiable, Hashable {
    let url: URL

    var id: String {
        fileName
    }

    var fileName: String {
        url.lastPathComponent
    }

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }
}

enum AuthScreenMode: String, CaseIterable, Identifiable {
    case signIn = "Sign In"
    case createAccount = "Create Account"
    case forgotPassword = "Forgot Password"

    var id: String { rawValue }
}

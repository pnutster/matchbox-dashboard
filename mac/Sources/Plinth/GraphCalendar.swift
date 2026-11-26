import Foundation
import CryptoKit
import AppKit

/// Microsoft Graph calendar → headline-shaped items for the Headlines carousel.
final class GraphCalendarService {
    static let shared = GraphCalendarService()

    private let lock = NSLock()
    private var items: [[String: Any]] = []
    private var accountName = ""
    private var lastError: String?
    private(set) var version = 0
    private var timers: [Timer] = []

    private var oauthVerifier = ""
    private var oauthState = ""
    private var oauthPort = 8787

    private let tokenURL: URL
    private let pendingOAuthURL: URL
    private let deviceCodeURL: URL
    private var devicePollTimer: Timer?

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.httpAdditionalHeaders = ["User-Agent": "MatchboxDashboard/1.0 (macOS info display)"]
        return URLSession(configuration: c)
    }()

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Plinth", isDirectory: true)
        tokenURL = dir.appendingPathComponent("graph-tokens.json")
        pendingOAuthURL = dir.appendingPathComponent("graph-oauth-pending.json")
        deviceCodeURL = dir.appendingPathComponent("graph-device-code.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private struct PendingOAuth: Codable {
        var verifier: String
        var state: String
        var port: Int
    }

    private struct PendingDeviceCode: Codable {
        var deviceCode: String
        var interval: Int
        var expires: Date
    }

    func start() {
        refresh()
        let t = Timer(timeInterval: 600, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timers.append(t)
        NotificationCenter.default.addObserver(forName: .plinthConfigChanged, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.refresh() }
        }
    }

    var snapshot: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "connected": hasTokens,
            "account": accountName,
            "items": items,
            "error": lastError as Any,
        ]
    }

    var headlinesFeed: [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        guard !items.isEmpty else { return nil }
        return ["name": "Outlook", "items": items]
    }

    var errorText: String? {
        lock.lock(); defer { lock.unlock() }
        return lastError
    }

    private var hasTokens: Bool {
        guard let t = loadTokens() else { return false }
        return !t.refreshToken.isEmpty || !t.accessToken.isEmpty
    }

    // MARK: - OAuth (PKCE)

    static func redirectURI(port: Int) -> String {
        "http://localhost:\(port)/api/graph/callback"
    }

    func beginAuth(port: Int) -> (url: String, error: String) {
        let clientId = ConfigStore.shared.string("graph.clientId", "").trimmingCharacters(in: .whitespaces)
        guard !clientId.isEmpty else { return (url: "", error: "Paste your Azure application (client) ID first") }
        let verifier = pkceVerifier()
        let challenge = pkceChallenge(verifier)
        let state = UUID().uuidString
        oauthVerifier = verifier
        oauthState = state
        oauthPort = port
        savePending(PendingOAuth(verifier: verifier, state: state, port: port))
        var c = URLComponents(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
        // Entra allows http://localhost but not http://127.0.0.1 for native redirect URIs.
        let redirect = Self.redirectURI(port: port)
        c.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: "openid profile offline_access User.Read Calendars.Read"),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = c.url else { return (url: "", error: "Couldn’t build sign-in URL") }
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        return (url: url.absoluteString, error: "")
    }

    func handleCallback(code: String, state: String, port: Int) -> String? {
        restorePendingOAuth()
        let usePort = oauthPort > 0 ? oauthPort : port
        guard !oauthVerifier.isEmpty, state == oauthState else {
            return "Sign-in session expired. Close this tab, open the manager, click Connect again, and finish Microsoft sign-in without refreshing this page."
        }
        let clientId = ConfigStore.shared.string("graph.clientId", "").trimmingCharacters(in: .whitespaces)
        let redirect = Self.redirectURI(port: usePort)
        var req = URLRequest(url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var fields: [String: String] = [
            "client_id": clientId,
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirect,
            "code_verifier": oauthVerifier,
        ]
        fields.merge(secretFields()) { _, n in n }
        req.httpBody = formBody(fields)
        let (tokens, err) = exchangeTokens(req)
        clearPendingOAuth()
        oauthVerifier = ""
        oauthState = ""
        guard let tokens else {
            if let err { return err }
            return "Couldn’t complete sign-in. In Entra, set Authentication → Advanced settings → Allow public client flows to Yes."
        }
        saveTokens(tokens)
        refresh()
        return nil
    }

    /// Preferred sign-in: no redirect URI — user enters a code at microsoft.com/devicelogin.
    func startDeviceSignIn() -> [String: Any] {
        let clientId = ConfigStore.shared.string("graph.clientId", "").trimmingCharacters(in: .whitespaces)
        guard !clientId.isEmpty else { return ["error": "Paste your Azure client ID first"] }
        var req = URLRequest(url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/devicecode")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var fields = [
            "client_id": clientId,
            "scope": "openid profile offline_access User.Read Calendars.Read",
        ]
        fields.merge(secretFields()) { _, n in n }
        req.httpBody = formBody(fields)
        let sem = DispatchSemaphore(value: 0)
        var out: [String: Any] = [:]
        session.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let data, code < 400,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let device = j["device_code"] as? String,
                  let user = j["user_code"] as? String else {
                let j = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                out["error"] = (j?["error_description"] as? String) ?? "Couldn’t start device sign-in (HTTP \(code))"
                return
            }
            let interval = (j["interval"] as? NSNumber)?.intValue ?? 5
            let expIn = (j["expires_in"] as? NSNumber)?.doubleValue ?? 900
            let pending = PendingDeviceCode(deviceCode: device, interval: interval, expires: Date().addingTimeInterval(expIn))
            if let enc = try? JSONEncoder().encode(pending) { try? enc.write(to: self.deviceCodeURL, options: .atomic) }
            out = [
                "user_code": user,
                "verification_uri": j["verification_uri"] as? String ?? "https://microsoft.com/devicelogin",
                "message": j["message"] as? String ?? "",
                "interval": interval,
            ]
        }.resume()
        sem.wait()
        return out
    }

    func pollDeviceSignIn() -> [String: Any] {
        guard let data = try? Data(contentsOf: deviceCodeURL),
              let pending = try? JSONDecoder().decode(PendingDeviceCode.self, from: data) else {
            return ["error": "No sign-in in progress — click Connect again"]
        }
        if pending.expires < Date() {
            try? FileManager.default.removeItem(at: deviceCodeURL)
            return ["error": "Device code expired — click Connect again"]
        }
        let clientId = ConfigStore.shared.string("graph.clientId", "").trimmingCharacters(in: .whitespaces)
        var req = URLRequest(url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var fields = [
            "client_id": clientId,
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            "device_code": pending.deviceCode,
        ]
        fields.merge(secretFields()) { _, n in n }
        req.httpBody = formBody(fields)
        let sem = DispatchSemaphore(value: 0)
        var out: [String: Any] = [:]
        session.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let data else { out["error"] = "No response"; return }
            let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let err = j?["error"] as? String {
                if err == "authorization_pending" { out["pending"] = true; return }
                if err == "slow_down" { out["pending"] = true; out["slow_down"] = true; return }
                out["error"] = (j?["error_description"] as? String) ?? err
                return
            }
            guard http < 400, let access = j?["access_token"] as? String else {
                out["error"] = "Unexpected token response"
                return
            }
            let refresh = j?["refresh_token"] as? String ?? ""
            let expIn = (j?["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            let tok = TokenStore(accessToken: access, refreshToken: refresh, expiresAt: Date().addingTimeInterval(expIn))
            self.saveTokens(tok)
            try? FileManager.default.removeItem(at: self.deviceCodeURL)
            self.refresh()
            out["ok"] = true
        }.resume()
        sem.wait()
        return out
    }

    func disconnect() {
        try? FileManager.default.removeItem(at: tokenURL)
        try? FileManager.default.removeItem(at: deviceCodeURL)
        lock.lock()
        items = []
        accountName = ""
        lastError = nil
        version += 1
        lock.unlock()
    }

    func refresh() {
        guard ConfigStore.shared.bool("calendar.enabled", false) else {
            lock.lock(); items = []; lastError = nil; version += 1; lock.unlock()
            return
        }
        guard let tokens = loadTokens(), !tokens.refreshToken.isEmpty || !tokens.accessToken.isEmpty else {
            lock.lock(); items = []; lastError = hasClientId ? "Not signed in to Outlook" : nil; version += 1; lock.unlock()
            return
        }
        Task { await fetchEvents(access: tokens) }
    }

    private var hasClientId: Bool {
        !ConfigStore.shared.string("graph.clientId", "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func clientSecret() -> String {
        ConfigStore.shared.string("graph.clientSecret", "").trimmingCharacters(in: .whitespaces)
    }

    private func secretFields() -> [String: String] {
        let s = clientSecret()
        return s.isEmpty ? [:] : ["client_secret": s]
    }

    // MARK: - Graph API

    private func fetchEvents(access tokens: TokenStore) async {
        var tok = tokens
        if tok.expiresAt.timeIntervalSinceNow < 120, !tok.refreshToken.isEmpty {
            guard let refreshed = await refreshAccess(refresh: tok.refreshToken) else {
                setErr("Couldn’t refresh Outlook sign-in — connect again")
                return
            }
            tok = refreshed
            saveTokens(tok)
        }
        guard !tok.accessToken.isEmpty else { setErr("Outlook not signed in"); return }

        let hours = max(1, min(168, ConfigStore.shared.int("calendar.hoursAhead", 24)))
        let maxEv = max(1, min(20, ConfigStore.shared.int("calendar.maxEvents", 8)))
        let now = Date()
        let end = now.addingTimeInterval(Double(hours) * 3600)
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        var c = URLComponents(string: "https://graph.microsoft.com/v1.0/me/calendarview")!
        c.queryItems = [
            .init(name: "startDateTime", value: fmt.string(from: now)),
            .init(name: "endDateTime", value: fmt.string(from: end)),
            .init(name: "$orderby", value: "start/dateTime"),
            .init(name: "$top", value: String(maxEv)),
            .init(name: "$select", value: "subject,start,end,location,webLink,isAllDay"),
        ]
        guard let url = c.url else { return }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(tok.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("outlook.timezone=\"\(TimeZone.current.identifier)\"", forHTTPHeaderField: "Prefer")

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 {
                setErr("Outlook sign-in expired — connect again")
                return
            }
            guard code < 400, let j = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                setErr("Bad calendar response (HTTP \(code))")
                return
            }
            let mapped = mapEvents(j["value"] as? [[String: Any]] ?? [])
                .sorted { (($0["date"] as? Double) ?? 0) < (($1["date"] as? Double) ?? 0) }
            let name = await fetchProfileName(token: tok.accessToken)
            lock.lock()
            items = mapped
            accountName = name
            lastError = mapped.isEmpty ? nil : nil
            version += 1
            lock.unlock()
            if mapped.isEmpty { setErr(nil) }
        } catch {
            setErr(error.localizedDescription)
        }
    }

    private func fetchProfileName(token: String) async -> String {
        var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me?$select=displayName")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode ?? 0 < 400,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let n = j["displayName"] as? String else { return "" }
        return n
    }

    private func parseGraphDateTime(_ s: String, timeZoneId: String) -> Date? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("Z") || trimmed.range(of: #"[+-]\d\d:\d\d$"#, options: .regularExpression) != nil {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: trimmed) { return d }
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: trimmed)
        }
        let tz = TimeZone(identifier: timeZoneId) ?? .current
        let fmts = ["yyyy-MM-dd'T'HH:mm:ss.SSSSSSS", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = tz
        for f in fmts {
            df.dateFormat = f
            if let d = df.date(from: trimmed) { return d }
        }
        return nil
    }

    private func mapEvents(_ raw: [[String: Any]]) -> [[String: Any]] {
        let cal = Calendar.current
        let localTz = TimeZone.current
        return raw.compactMap { ev in
            guard let subject = ev["subject"] as? String, !subject.isEmpty else { return nil }
            let startObj = ev["start"] as? [String: Any]
            let endObj = ev["end"] as? [String: Any]
            let startStr = (startObj?["dateTime"] as? String) ?? ""
            let endStr = (endObj?["dateTime"] as? String) ?? ""
            let tzId = (startObj?["timeZone"] as? String) ?? localTz.identifier
            guard let start = parseGraphDateTime(startStr, timeZoneId: tzId) else { return nil }
            let end = parseGraphDateTime(endStr, timeZoneId: (endObj?["timeZone"] as? String) ?? tzId)
            let allDay = (ev["isAllDay"] as? Bool) ?? false
            let timeFmt = DateFormatter()
            timeFmt.timeZone = localTz
            timeFmt.dateStyle = .none
            timeFmt.timeStyle = .short
            let dayFmt = DateFormatter()
            dayFmt.timeZone = localTz
            dayFmt.dateFormat = "EEE"
            let dayDateFmt = DateFormatter()
            dayDateFmt.timeZone = localTz
            dayDateFmt.setLocalizedDateFormatFromTemplate("EEE MMM d")
            let isToday = cal.isDateInToday(start)
            let dateLabel = isToday ? "Today" : dayDateFmt.string(from: start)
            let timeDisplay: String = allDay ? "All day" : timeFmt.string(from: start)
            let timeLabel = allDay
                ? (isToday ? "Today · All day" : "\(dateLabel) · All day")
                : (isToday ? "Today · \(timeDisplay)" : "\(dateLabel) · \(timeDisplay)")
            var parts: [String] = []
            if let loc = (ev["location"] as? [String: Any])?["displayName"] as? String, !loc.isEmpty {
                parts.append(loc)
            }
            if let end, !allDay {
                let mins = max(0, Int(end.timeIntervalSince(start) / 60))
                if mins > 0 { parts.append("\(mins) min") }
            }
            var item: [String: Any] = [
                "title": subject,
                "subtitle": parts.joined(separator: " · "),
                "dateLabel": dateLabel,
                "timeDisplay": timeDisplay,
                "timeLabel": timeLabel,
                "calendar": true,
                "date": start.timeIntervalSince1970 * 1000,
            ]
            if let link = ev["webLink"] as? String, !link.isEmpty { item["link"] = link }
            return item
        }
    }

    // MARK: - Tokens

    private struct TokenStore: Codable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
    }

    private func loadTokens() -> TokenStore? {
        guard let data = try? Data(contentsOf: tokenURL) else { return nil }
        return try? JSONDecoder().decode(TokenStore.self, from: data)
    }

    private func saveTokens(_ t: TokenStore) {
        if let data = try? JSONEncoder().encode(t) {
            try? data.write(to: tokenURL, options: .atomic)
        }
    }

    private func exchangeTokens(_ req: URLRequest) -> (TokenStore?, String?) {
        let sem = DispatchSemaphore(value: 0)
        var out: TokenStore?
        var errMsg: String?
        session.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let data else { errMsg = "No response from Microsoft"; return }
            let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if code >= 400 || j?["access_token"] == nil {
                errMsg = (j?["error_description"] as? String) ?? (j?["error"] as? String)
                    ?? "Token request failed (HTTP \(code))"
                if errMsg?.contains("client_secret") == true || errMsg?.contains("7000218") == true {
                    errMsg = (errMsg ?? "") + " Enable “Allow public client flows” under Entra → Authentication → Advanced settings."
                }
                return
            }
            guard let access = j?["access_token"] as? String else { return }
            let refresh = j?["refresh_token"] as? String ?? ""
            let expIn = (j?["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            out = TokenStore(accessToken: access, refreshToken: refresh,
                             expiresAt: Date().addingTimeInterval(expIn))
        }.resume()
        sem.wait()
        return (out, errMsg)
    }

    private func savePending(_ p: PendingOAuth) {
        if let data = try? JSONEncoder().encode(p) { try? data.write(to: pendingOAuthURL, options: .atomic) }
    }

    private func restorePendingOAuth() {
        guard let data = try? Data(contentsOf: pendingOAuthURL),
              let p = try? JSONDecoder().decode(PendingOAuth.self, from: data) else { return }
        oauthVerifier = p.verifier
        oauthState = p.state
        oauthPort = p.port
    }

    private func clearPendingOAuth() {
        try? FileManager.default.removeItem(at: pendingOAuthURL)
    }

    private func formBody(_ fields: [String: String]) -> Data {
        fields.map { "\(formEncode($0.key))=\(formEncode($0.value))" }.joined(separator: "&").data(using: .utf8) ?? Data()
    }

    private func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func refreshAccess(refresh: String) async -> TokenStore? {
        let clientId = ConfigStore.shared.string("graph.clientId", "").trimmingCharacters(in: .whitespaces)
        var req = URLRequest(url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var fields: [String: String] = [
            "client_id": clientId,
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "scope": "openid profile offline_access User.Read Calendars.Read",
        ]
        fields.merge(secretFields()) { _, n in n }
        req.httpBody = formBody(fields)
        return await withCheckedContinuation { cont in
            session.dataTask(with: req) { data, resp, _ in
                guard let data,
                      (resp as? HTTPURLResponse)?.statusCode ?? 0 < 400,
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let access = j["access_token"] as? String else {
                    cont.resume(returning: nil)
                    return
                }
                let newRefresh = j["refresh_token"] as? String ?? refresh
                let expIn = (j["expires_in"] as? NSNumber)?.doubleValue ?? 3600
                cont.resume(returning: TokenStore(accessToken: access, refreshToken: newRefresh,
                                                expiresAt: Date().addingTimeInterval(expIn)))
            }.resume()
        }
    }

    private func setErr(_ e: String?) {
        lock.lock()
        lastError = e
        version += 1
        lock.unlock()
    }

 

    // MARK: - PKCE

    private func pkceVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    private func pkceChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
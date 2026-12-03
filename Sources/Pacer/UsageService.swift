import Foundation

/// 5시간/7일 창 한 칸.
struct UsageWindow {
    let pct: Int
    let resetsAt: Date?
}

/// 주간 모델별(scoped) 한도 한 칸 — 예: Fable 전용 주간 쿼터. (API limits[].weekly_scoped)
struct ScopedLimit {
    let name: String    // 모델 표시명 (API scope.model.display_name — 예: "Fable")
    let pct: Int
    let resetsAt: Date? // 미사용이면 null
}

/// 주간 사용량 소스 분해 한 행 — 예: Claude Code 74% / Chats 26%. (API seven_day_breakdown.rows[])
struct BreakdownRow {
    let name: String    // 표시명 (display_name — "Claude Code" / "Chats" / "Cowork" / "Other")
    let pct: Int        // 주간 사용량 중 이 소스의 비중(%)
}

/// usage API 응답 정규화 결과.
struct Usage {
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    let weeklyScoped: [ScopedLimit]   // 주간 모델별 한도(Fable 등). limits 배열 기반 — 모델 늘면 자동 반영
    let hasSession: Bool              // 5시간 세션 한도가 존재하는가. 인증된 Ultra 는 false (응답에 session 한도 자체가 없음)
    let breakdown: [BreakdownRow]     // 주간 사용량 소스 분해 (세션 없음 모드의 Usage 탭 대체 데이터)
}

enum UsageError: Error, CustomStringConvertible {
    case noToken
    case http(Int)
    case network(String)
    case decode

    var description: String {
        switch self {
        case .noToken: return "no-token"
        case .http(let c): return c == 429 ? "rate limited — retry shortly" : "http-\(c)"
        case .network(let m): return "net-\(m)"
        case .decode: return "decode"
        }
    }
}

/// macOS Keychain 의 Claude Code OAuth 토큰으로 Anthropic usage API 를 조회한다.
/// (usage.py 포팅. /api/oauth/usage 는 비공식 엔드포인트라 변경될 수 있음.)
struct UsageService {
    static let keychainService = "Claude Code-credentials"
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    static let oauthBeta = "oauth-2025-04-20"

    /// Keychain 의 claudeAiOauth dict (token / subscriptionType 공통 소스).
    /// `refresh()` 가 한 번 읽어 token·plan·authed·fetch 로 전달하면 `security` 서브프로세스 1회로 끝남.
    func oauthDict() -> [String: Any]? {
        // 현재 사용자 계정 항목 우선 — 같은 서비스명에 account 가 다른 항목(예: "unknown", mcpOAuth 만 보유)이
        // 섞여 있으면 서비스명만으로는 토큰 없는 쪽이 먼저 잡혀 로그인 게이트에 갇힘
        if let dict = readOAuthDict(account: NSUserName()) { return dict }

        // 폴백: 서비스명만으로 조회 (account 표기가 다른 구버전·특수 환경)
        return readOAuthDict(account: nil)
    }

    /// @param account Keychain account 필터 (nil 이면 서비스명만으로 조회)
    /// @returns 해당 항목의 claudeAiOauth dict (항목 없음·파싱 불가·키 없음 → nil)
    private func readOAuthDict(account: String?) -> [String: Any]? {
        // security 인자 구성 — account 가 있으면 -a 로 항목을 특정
        var args = ["find-generic-password", "-s", Self.keychainService]
        if let account { args += ["-a", account] }
        args.append("-w")

        // security 서브프로세스 실행 (실패·비0 종료 → nil)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do { try proc.run() } catch { return nil }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }

        // 비밀값(JSON) 에서 claudeAiOauth 추출
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return obj?["claudeAiOauth"] as? [String: Any]
    }

    /// access token (이미 읽어둔 dict 재사용 가능).
    func token(from dict: [String: Any]? = nil) -> String? {
        (dict ?? oauthDict())?["accessToken"] as? String
    }

    /// Claude Code 인증 토큰 존재 여부 (온보딩 분기용).
    func hasCredentials(from dict: [String: Any]? = nil) -> Bool { token(from: dict) != nil }

    /// 구독 플랜 + 등급 — Keychain rateLimitTier 기반 ("Ultra" / "Max" / "Pro").
    /// 즉시·오프라인 표시용. 단 이 값은 토큰 재발급 전까지 stale(플랜 변경 미반영)이라
    /// refresh 는 `fetchPlan()`(서버 profile) 으로 덮어써 라이브 값을 우선한다.
    func plan(from dict: [String: Any]? = nil) -> String? {
        guard let d = dict ?? oauthDict() else { return nil }
        let tier = (d["rateLimitTier"] as? String) ?? ""
        if let label = Self.planLabel(fromTier: tier) { return label }
        // 폴백: subscriptionType ("max" → "Max")
        if let sub = d["subscriptionType"] as? String { return sub.capitalized }
        return nil
    }

    /// rateLimitTier 문자열 → 표시 라벨. Keychain·profile 양쪽에서 공유.
    /// 2026-10-30 개편 명칭 — 구 Max 20x = Ultra, 구 Max 5x = Max (tier 문자열 자체는 그대로 max_20x/max_5x)
    static func planLabel(fromTier tier: String) -> String? {
        if tier.contains("max_20x") { return "Ultra" }
        if tier.contains("max_5x") { return "Max" }
        if tier.contains("pro") { return "Pro" }
        if tier.contains("free") { return "Free" }
        return nil
    }

    /// 실시간 플랜 — /api/oauth/profile 의 organization.plan_display_name(1순위) / rate_limit_tier(폴백) 기반.
    /// Keychain rateLimitTier 는 토큰 재발급 전까지 stale 이므로(플랜 업그레이드 시 usage·리셋만 갱신되고
    /// 라벨은 옛 등급 유지) 서버 값을 진실 소스로 쓴다. 실패 시 nil → 호출부가 Keychain 값 유지.
    func fetchPlan(from dict: [String: Any]? = nil) async -> String? {
        guard let tok = token(from: dict) else { return nil }

        var req = URLRequest(url: Self.profileURL)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.oauthBeta, forHTTPHeaderField: "anthropic-beta")

        // profile 조회 (실패·비200·파싱불가 → nil, Keychain 폴백)
        guard
            let (data, resp) = try? await Self.session.data(for: req),
            (resp as? HTTPURLResponse)?.statusCode == 200,
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let org = obj["organization"] as? [String: Any]
        // 서버가 주는 표시명 우선 (개편 후 tier 는 max_20x 그대로인데 표시명만 "Ultra" 로 바뀜)
        if let name = (org?["plan_display_name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            return name
        }
        let tier = (org?["rate_limit_tier"] as? String) ?? ""
        return Self.planLabel(fromTier: tier)
    }

    /// usage 전용 세션 — 캐시 완전 비활성. API 가 Cache-Control 을 안 줘서 URLSession 휴리스틱 캐시가
    /// 낡은 응답을 재사용했음 (새로고침해도 몇 시간 전 값 + 전부 "리셋 중", 재시작해야 복구되던 버그).
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: cfg)
    }()

    /// usage API 호출 → 정규화된 Usage.
    func fetch(from dict: [String: Any]? = nil) async -> Result<Usage, UsageError> {
        guard let tok = token(from: dict) else { return .failure(.noToken) }

        var req = URLRequest(url: Self.usageURL)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.oauthBeta, forHTTPHeaderField: "anthropic-beta")

        do {
            let (data, resp) = try await Self.session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return .failure(.http(http.statusCode))
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(.decode)
            }
            return .success(Self.parse(obj))
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    /// API 응답 → {five_hour, seven_day, weeklyScoped, hasSession, breakdown}.
    /// 세션·주간은 데스크탑 앱과 동일하게 `limits` 배열을 우선 사용(값 불일치 방지), 없으면 구 top-level 필드로 폴백.
    /// 세션 유무는 플랜명이 아니라 응답으로 판별 — 미인증 Ultra 는 임시 세션 한도가 다시 보일 수 있음.
    static func parse(_ obj: [String: Any]) -> Usage {
        let limits = obj["limits"] as? [[String: Any]] ?? []

        // limits 배열에서 kind 로 창 찾기 (percent·resets_at) — 데스크탑 앱과 같은 소스
        func limitWindow(_ kind: String) -> UsageWindow? {
            guard let l = limits.first(where: { ($0["kind"] as? String) == kind }) else { return nil }
            let pct = (l["percent"] as? NSNumber)?.intValue ?? 0
            return UsageWindow(pct: pct, resetsAt: parseReset(l["resets_at"]))
        }
        // 구 top-level 필드(five_hour/seven_day) — limits 없을 때만 폴백
        func legacyWindow(_ key: String) -> UsageWindow? {
            guard
                let w = obj[key] as? [String: Any],
                let util = w["utilization"] as? NSNumber
            else { return nil }
            return UsageWindow(pct: Int(util.doubleValue.rounded()), resetsAt: parseReset(w["resets_at"]))
        }

        // 주간 모델별 scoped 한도(Fable 등) — limits 배열에서 추출. 모델명은 응답에 박혀 나옴(하드코딩 X)
        var scoped: [ScopedLimit] = []
        for l in limits where (l["kind"] as? String) == "weekly_scoped" {
            let name = ((l["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
            let pct = (l["percent"] as? NSNumber)?.intValue ?? 0
            scoped.append(ScopedLimit(name: name ?? "Model", pct: pct, resetsAt: parseReset(l["resets_at"])))
        }

        // 주간 사용량 소스 분해 (Claude Code / Chats / Cowork / Other) — 세션 없음 모드의 Usage 탭용
        let rows = (obj["seven_day_breakdown"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        let breakdown: [BreakdownRow] = rows.compactMap { r in
            guard let name = r["display_name"] as? String else { return nil }
            return BreakdownRow(name: name, pct: (r["percent"] as? NSNumber)?.intValue ?? 0)
        }

        let fiveHour = limitWindow("session") ?? legacyWindow("five_hour")
        return Usage(
            fiveHour: fiveHour,
            sevenDay: limitWindow("weekly_all") ?? legacyWindow("seven_day"),
            weeklyScoped: scoped,
            hasSession: fiveHour != nil,
            breakdown: breakdown
        )
    }

    /// epoch(Number) 또는 ISO8601(String) → Date.
    static func parseReset(_ value: Any?) -> Date? {
        if let n = value as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue) }
        if let s = value as? String {
            let withFrac = ISO8601DateFormatter()
            withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return withFrac.date(from: s) ?? ISO8601DateFormatter().date(from: s)
        }
        return nil
    }
}

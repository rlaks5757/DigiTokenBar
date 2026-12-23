import Foundation
import Security

enum LimitsError: Error, Equatable {
    case keychainAccessDisabled
    case keychainUnavailable(OSStatus)
    case keychainInteractionNotAllowed
    case credentialFormat
    /// 자격증명은 읽혔지만 Claude 계정 OAuth(`claudeAiOauth`)가 없다 — MCP 서버 OAuth 상태만 들어있는 경우.
    /// Claude Code 2.1.x 에서 관측된다. 형식 오류가 아니라 재로그인이 필요한 상태라 따로 구분한다.
    case credentialMissingAccountOAuth
    case httpStatus(Int)
    /// 429 — 서버가 지정한 Retry-After(초, 없으면 nil). 폴링 백오프 판단에 사용.
    case rateLimited(retryAfter: TimeInterval?)

    // ── claude.ai 세션 키 경로 (SessionKeyLimitsProvider)
    /// 세션 키가 저장돼 있지 않다 — 키를 안 쓰는 사용자의 정상 상태다. 체인은 조용히 OAuth 로 내려간다.
    case sessionKeyMissing
    /// 붙여넣은 값이 세션 키 형식이 아니다(설정 화면 검증).
    case sessionKeyMalformed
    /// 세션 키가 만료·무효 — 브라우저에서 다시 복사해야 한다. claude.ai 는 401 뿐 아니라 **403** 으로도
    /// 거절하므로(조직 스코프가 아닌 `/api/organizations` 의 403 이 그 신호다) 양쪽을 여기로 접는다.
    case sessionKeyInvalid
    /// 키는 유효하지만 한도를 볼 수 있는 조직이 없다(전부 403).
    case sessionKeyNoOrganization
}

/// Claude 한도 조회 추상화 — 실 구현(OAuthLimitsProvider) 또는 테스트 스텁 주입.
protocol ClaudeLimitsProviding: Sendable {
    func fetch(allowKeychainPrompt: Bool) async throws -> LimitStatus
}

/// 공식 한도 % 조회 — Claude Code 자격증명(Keychain)의 OAuth 토큰으로 usage endpoint 호출.
/// 비공식 endpoint 이므로 실패해도 토큰 표시에는 영향 없음 (한도 섹션만 숨김).
struct OAuthLimitsProvider: ClaudeLimitsProviding, Sendable {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private let accessTokenCache: OAuthAccessTokenCache

    init(accessTokenCache: OAuthAccessTokenCache = .shared) {
        self.accessTokenCache = accessTokenCache
    }

    func fetch(allowKeychainPrompt: Bool = false) async throws -> LimitStatus {
        // 사용자 갱신은 캐시를 건너뛴다. 이전 계정의 토큰이 아직 유효하면 401 이 안 나고,
        // 메모리 캐시가 Keychain 의 새 계정을 영원히 가린다(#300). 자동 폴은 false 그대로 —
        // 키체인 다이얼로그를 띄우면 안 된다.
        let token = try await accessTokenCache.accessToken(
            allowKeychainPrompt: allowKeychainPrompt,
            bypassCache: allowKeychainPrompt)
        var activeToken = token
        var status: LimitStatus
        do {
            status = try await fetchStatus(accessToken: token)
        } catch let error as LimitsError {
            guard case .httpStatus(let httpStatus) = error, httpStatus == 401 || httpStatus == 403 else {
                throw error
            }
            await accessTokenCache.invalidate(removePersistentCache: true)
            let refreshed = try await accessTokenCache.accessToken(
                allowKeychainPrompt: allowKeychainPrompt, bypassCache: true)
            guard refreshed != token else { throw error }
            status = try await fetchStatus(accessToken: refreshed)
            activeToken = refreshed
        }
        // 플랜은 usage 응답이 아니라 방금 읽은 자격증명(캐시)에 담겨 있다 — 추가 Keychain 접근 없음.
        let plan = await accessTokenCache.planInfo()
        status.subscriptionType = plan.subscriptionType
        status.rateLimitTier = plan.rateLimitTier
        // 계정 식별(이메일·조직) — 같은 기기에서 두 계정이 하나의 Keychain 항목을 번갈아 덮어쓰면
        // 한도 바가 어느 계정 것인지 소리 없이 뒤바뀐다. 토큰의 실제 주인을 profile endpoint 로
        // 조회해 라벨링한다. best-effort: 실패해도 한도 표시는 그대로 (라벨만 생략).
        if let identity = await OAuthProfileCache.shared.identity(accessToken: activeToken) {
            status.accountEmail = identity.email
            status.accountOrganizationName = identity.organizationName
        }
        return status
    }

    private func fetchStatus(accessToken: String) async throws -> LimitStatus {
        var request = URLRequest(url: Self.usageURL, timeoutInterval: 15)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 429 {
                throw LimitsError.rateLimited(retryAfter: Self.retryAfterSeconds(http))
            }
            throw LimitsError.httpStatus(http.statusCode)
        }
        return try JSONDecoder().decode(LimitStatus.self, from: data)
    }

    /// Retry-After 헤더(초 형식만) 파싱 — HTTP-date 형식·비정상 값은 nil(백오프 기본값 사용).
    /// 서버가 과도한 값을 줘도 1시간으로 캡.
    static func retryAfterSeconds(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)),
              seconds > 0 else { return nil }
        return min(seconds, 3600)
    }
}

/// OAuth 토큰의 실제 주인(계정 이메일·조직명). usage 응답에는 계정 정보가 없어 profile endpoint 로 조회한다.
struct AccountIdentity: Equatable, Sendable {
    let email: String
    let organizationName: String?
}

/// profile 조회 캐시 — 토큰이 바뀌지 않는 한 계정 주인도 바뀌지 않으므로 토큰당 1회만 네트워크를 탄다
/// (한도 폴링마다 HTTP 요청이 2배가 되는 것을 방지). 실패는 캐시하지 않는다 — 토큰이 바뀐 직후 조회가
/// 실패했을 때 이전 계정 라벨을 계속 보여주면 라벨링이 없느니만 못하다(잘못된 계정 표시).
actor OAuthProfileCache {
    static let shared = OAuthProfileCache()
    private var cachedToken: String?
    private var cachedIdentity: AccountIdentity?

    func identity(accessToken: String) async -> AccountIdentity? {
        if cachedToken == accessToken { return cachedIdentity }
        guard let identity = await Self.fetchIdentity(accessToken: accessToken) else { return nil }
        cachedToken = accessToken
        cachedIdentity = identity
        return identity
    }

    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    private static func fetchIdentity(accessToken: String) async -> AccountIdentity? {
        var request = URLRequest(url: profileURL, timeoutInterval: 15)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return OAuthProfileData.identity(from: data)
    }
}

/// profile 응답 파싱 — 순수 함수로 분리해 픽스처로 테스트한다.
enum OAuthProfileData {
    /// `{"account":{"email":...},"organization":{"name":...}}` → AccountIdentity.
    /// email 이 없거나 비면 응답 전체를 버린다(부분 라벨은 오인 소지) — organization 은 선택.
    static func identity(from data: Data) -> AccountIdentity? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let account = json["account"] as? [String: Any],
            let email = account["email"] as? String, !email.isEmpty
        else {
            return nil
        }
        let organization = json["organization"] as? [String: Any]
        let orgName = (organization?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return AccountIdentity(email: email, organizationName: orgName)
    }
}

actor OAuthAccessTokenCache {
    static let shared = OAuthAccessTokenCache()
    private var cachedCredential: OAuthCredentialData.Credential?
    private let credentialsFileURL: URL
    private let silentReadBudget: TimeInterval

    /// 자동 경로 무프롬프트 읽기 "무장" 상태 — 직전 사용자 동작 경로에서 무프롬프트 읽기가
    /// 성공했는지. 인메모리 전용이다. 앱을 재기동하면 해제되고 세션당 1회 갱신 버튼을 눌러야
    /// 하는데, 그게 허용된 한계다(영속화하면 ACL 이 바뀐 뒤에도 무장이 남아 팝업을 부른다).
    ///
    /// `invalidate()` 는 이 값을 건드리지 않는다 — 401 재시도가 무장된 재읽기에 의존한다.
    private var silentAutoReadArmed = false

    init(credentialsFileURL: URL? = nil, silentReadBudget: TimeInterval = 2.0) {
        self.credentialsFileURL = credentialsFileURL ?? Self.defaultCredentialsFileURL
        self.silentReadBudget = silentReadBudget
    }

    /// 테스트 전용 — 무장 상태를 직접 세우고 읽는다. 프로덕션에서 무장은 사용자 동작 경로에서만
    /// 세워지므로(`accessToken(allowKeychainPrompt: true)`), 자동 경로 단독 테스트가
    /// 프롬프트 경로를 먼저 태우지 않고도 무장/해제 양쪽을 검증할 수 있게 한다.
    func setArmedForTesting(_ armed: Bool) { silentAutoReadArmed = armed }
    func isArmedForTesting() -> Bool { silentAutoReadArmed }

    static var defaultCredentialsFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
    }

    func accessToken(allowKeychainPrompt: Bool, bypassCache: Bool = false) throws -> String {
        // 파일 크리덴셜(~/.claude/.credentials.json) — 키체인 무관, 프롬프트 없음.
        // 캐시 히트보다 파일을 먼저 본다. `/login` 으로 같은 팀의 다른 메일로 갈아타면 파일이
        // 새 *유효* 토큰으로 덮이는데, 만료만 보고 캐시를 돌려주면 공식 5h/주 바가 이전 계정에
        // 붙고 컴패니언 EXP 만 로컬 jsonl 로 계속 오른다(#227).
        if let credential = try Self.readClaudeCredentialsFile(url: credentialsFileURL) {
            cachedCredential = credential
            return credential.accessToken
        }

        if !bypassCache, let cachedCredential, !cachedCredential.isExpired {
            return cachedCredential.accessToken
        }

        // 자동(타이머) 경로는 **무장됐을 때만** Claude Keychain 을 무프롬프트로 읽는다.
        // 배경(#210): no-UI 쿼리(kSecUseAuthenticationUIFail/LAContext)로도 잠긴·미승인 login
        // 키체인의 '암호 입력' 다이얼로그는 억제되지 않는다 — 실측으로 SecItemCopyMatching 이
        // 13초간 블록하며 팝업을 띄웠다. 그래서 오랫동안 자동 경로는 키체인을 **일절** 읽지 않았다.
        //
        // 그런데 그 전제(파일이 유효 토큰을 들고 있다)가 무너졌다: Claude Code 가 이제 Keychain 만
        // 갱신해 `~/.claude/.credentials.json` 의 토큰이 49일째 만료 상태였다(2026-12-23 실측).
        // → 자동 경로에 무프롬프트 토큰 공급원이 하나도 없어 사용자가 하루 서너 번 갱신을 눌러야 했다.
        //
        // 세 조건을 모두 만족할 때만 읽는다. 하나라도 어긋나면 조회 0회로 여기서 끝낸다:
        //   ① 게이트가 비활성이 아닐 것            (KeychainAccessGate — 사용자가 끈 기능을 되살리지 않는다)
        //   ② 기본 키체인이 잠겨 있지 않을 것      (상태 조회 — 항목 조회가 아니라 상태 조회라 팝업이 없다)
        //   ③ 무장 상태일 것                        (직전 사용자 동작에서 무프롬프트 읽기가 **예산 안에** 성공)
        // 읽기가 실패하거나 예산을 넘겨 오래 걸리면 즉시 해제한다.
        //
        // ⚠ 팝업 상한의 정확한 범위: "최악의 경우 1회" 는 **다이얼로그가 예산(`silentReadBudget`)보다
        // 오래 걸릴 때만** 성립한다. 자동 경로에서 해제를 거는 트리거가 실패와 예산 초과뿐이기 때문이다
        // (사용자 경로는 진입할 때 따로 해제한다 — 아래 `silentAutoReadArmed = false`).
        // 아직 닫히지 않은 구멍 2개(설계의 구조적 한계 — 리뷰에서 Warning 으로 분류, 즉시 수정 대상 아님):
        //   (a) 이미 떠 있던 다이얼로그를 사용자가 2초 안에 눌러 치우면 읽기는 "빠른 성공"과
        //       구분되지 않아 무장이 유지되고, 다음 주기에 또 뜰 수 있다.
        //   (b) 한 번의 읽기 안에서도, 데이터 조회가 빠르게 성공했는데 그 항목에 claudeAiOauth 가
        //       없으면 `continue` 로 **다음 계정을 조회한다**(아래 루프 참조).
        //       `prioritizedAccountNames` 는 계정을 정렬만 하고 거르지 않으므로, 항목이 2개 이상인
        //       환경(acct="unknown" MCP 전용 + 계정 토큰 — 이 코드가 스스로 상정하는 구성)에서
        //       도달 가능하다. 빨랐으므로 루프의 `deadline` 검사는 통과한다.
        // 완전히 닫으려면 "자동 경로는 계정 1개만 시도한다" 같은 다른 축이 필요하다 —
        // 다이얼로그 소요 시간을 신뢰 신호로 쓰는 설계로는 여기까지다.
        if !allowKeychainPrompt, silentAutoReadArmed, !KeychainAccessGate.isDisabled {
            if autoSilentReadIsPermitted() {
                if let credential = autoSilentRead() {
                    // 만료 토큰은 캐시하지도 반환하지도 않되 **무장은 유지**한다. 캐시는 만료 60초 전에
                    // 미리 만료 처리하는데, Claude Code 가 아직 회전시키지 않았으면 정상 상태다.
                    // 여기서 해제하면 첫 만료 한 번에 자동 경로가 죽어 버튼 누르기로 되돌아간다.
                    if !credential.isExpired {
                        cachedCredential = credential
                        return credential.accessToken
                    }
                    // 예산 초과로 이미 해제됐을 수 있으므로 실제 상태를 찍는다 — "still armed" 고정은 거짓이 된다.
                    AppLog.write("keychain read [auto-silent]: token expired, not cached (armed=\(silentAutoReadArmed))")
                }
            }
        }

        // 토큰을 못 구한 자동 경로는 여기서 끝난다 — 한도는 stale 로 두고 사용자가 갱신을 누른다.
        // 파일이 있는데 계정 OAuth 만 없으면 재로그인이 답이므로 그때만 안내를 바꾼다 — 판정은
        // 이 분기 안에서 해야 사용자 경로가 파일을 두 번 읽지 않는다.
        // (사용자 갱신은 `bypassCache: true` 로 들어온다(#300) — 옛 토큰이 아직 유효해도 위쪽에서
        //  캐시를 돌려주면 계정 전환이 버튼으로도 안 끝난다.)
        guard allowKeychainPrompt else {
            throw Self.credentialsFileIsAccountOAuthMissing()
                ? LimitsError.credentialMissingAccountOAuth
                : LimitsError.keychainInteractionNotAllowed
        }

        // 사용자 동작 경로: 무프롬프트로 먼저 시도(과거 '항상 허용'했다면 조용히 성공), 안 되면 프롬프트를
        // 동반해 읽어 최초 1회 '항상 허용'을 유도한다.
        //
        // 무장은 여기서만 세운다. 들어오자마자 해제해 두어야 취소된 프롬프트 뒤에 옛 무장이 남지 않는다.
        silentAutoReadArmed = false
        if let credential = armingSilentRead(mode: "user-silent") {
            cachedCredential = credential
            return credential.accessToken
        }
        let credential = try Self.readClaudeKeychain(allowKeychainPrompt: true)
        AppLog.write("keychain read [user-prompt]: succeeded")
        // 프롬프트로 성공했다는 건 사용자가 방금 '허용' 또는 '항상 허용'을 눌렀다는 뜻이다.
        // '항상 허용'이었다면 지금 무프롬프트 재읽기가 **예산 안에** 성공한다 → 그때만 무장한다.
        // 이 재읽기가 없으면 사용자가 '항상 허용'을 눌러도 다음 자동 주기가 또 실패해 버튼을 다시 눌러야 한다.
        _ = armingSilentRead(mode: "user-reread")
        cachedCredential = credential
        return credential.accessToken
    }

    /// 사용자 동작 경로의 무프롬프트 읽기 — 성공하고 **예산 안에 끝났을 때만** 무장한다.
    ///
    /// 왜 시간을 재는가: 이 코드 자신의 전제(#210)가 "no-UI 쿼리로도 다이얼로그는 억제되지 않는다"
    /// 이다. 그 전제가 참이면 무프롬프트 읽기의 "성공"은 "조용히 읽혔다"가 아니라 **"다이얼로그가
    /// 떠서 사용자가 눌렀다"** 일 수도 있고, 그게 '한 번만 허용'이면 무장이 부당하게 선다
    /// → 이후 자동 주기가 팝업을 띄운다(막으려던 바로 그 증상). 사람이 다이얼로그를 처리하는 데는
    /// **보통** 예산(2초)보다 오래 걸리므로, 경과 시간을 그 정황의 신호로 쓴다.
    ///
    /// **완전한 판별은 아니다.** 이미 떠 있던 다이얼로그를 2초 안에 '한 번만 허용'으로 치우면
    /// 빠른 성공과 구분되지 않아 무장이 부당하게 선다 — `accessToken` 주석의 구멍 (a) 다.
    /// 시간은 이 설계가 쓸 수 있는 최선의 근사이고, 상한이 아니라 정황 신호다.
    ///
    /// **`deadline` 은 넘기지 않는다.** 넘기면 느린 읽기가 nil 로 끝나 호출부가 프롬프트 동반
    /// 읽기로 떨어지고, 다이얼로그를 오히려 한 번 더 부른다. 사용자 경로의 계약은 "읽기는 끝까지
    /// 한다" 이므로 **값은 쓰되 무장만 하지 않는다.**
    ///
    /// 이 함수는 `silentAutoReadArmed` 를 **true 로만** 쓴다. 여기서 해제까지 하면 호출부
    /// 진입의 `silentAutoReadArmed = false` 가 잉여가 되어 그 줄을 지우는 뮤테이션이 살아난다.
    private func armingSilentRead(mode: String) -> OAuthCredentialData.Credential? {
        let started = Date()
        let credential = Self.readClaudeKeychainSilently(mode: mode)
        let elapsed = Date().timeIntervalSince(started)
        let took = String(format: "%.2f", elapsed)

        guard let credential else {
            // '한 번만 허용' 추정은 user-reread 에만 유효하다 — user-silent 의 실패는 그냥
            // "아직 승인 전" 이고, 바로 아래에서 프롬프트 동반 읽기로 승인을 유도한다.
            let hint = mode == "user-reread" ? " (allow-once?)" : ""
            AppLog.write("keychain read [\(mode)]: failed in \(took)s — not armed\(hint)")
            return nil
        }
        if elapsed > silentReadBudget {
            // 다이얼로그가 떴다가 처리된 정황이다. 값은 이미 얻었으니 쓰되 무장하지 않는다.
            AppLog.write("keychain read [\(mode)]: succeeded in \(took)s > budget \(silentReadBudget)s — not armed (dialog?)")
        } else {
            silentAutoReadArmed = true
            AppLog.write("keychain read [\(mode)]: succeeded in \(took)s — auto-silent armed")
        }
        return credential
    }

    /// 자동 무프롬프트 읽기의 선행 조건(잠금 상태). 실패하면 해제하지 않는다 — 잠금은 일시적이라
    /// 잠금 해제 후 자동 경로가 그대로 재개돼야 한다.
    private func autoSilentReadIsPermitted() -> Bool {
        guard KeychainLockState.isDefaultKeychainUnlocked() else {
            AppLog.write("keychain read [auto-silent] skipped: default keychain locked or unreadable")
            return false
        }
        return true
    }

    /// 무장된 자동 경로의 무프롬프트 읽기. 실패하거나 예산(`silentReadBudget`)을 넘기면 해제한다.
    /// 예산은 `deadline` 으로도 **읽기 안쪽에** 전달한다 — 조회 사이에서 끊어야 두 번째 팝업을 막는다.
    /// 끝나고 재는 경과 시간은 그걸로 못 막으므로 해제 판정에만 쓴다.
    private func autoSilentRead() -> OAuthCredentialData.Credential? {
        let started = Date()
        let credential = Self.readClaudeKeychainSilently(
            mode: "auto-silent", deadline: started.addingTimeInterval(silentReadBudget))
        let elapsed = Date().timeIntervalSince(started)

        guard credential != nil else {
            silentAutoReadArmed = false
            AppLog.write("keychain auto-silent disarmed: read failed (\(String(format: "%.2f", elapsed))s)")
            return nil
        }
        if elapsed > silentReadBudget {
            // 값은 얻었으니 쓰되, 이번 읽기가 블록됐다는 뜻이므로 다음 주기는 시도하지 않는다.
            silentAutoReadArmed = false
            AppLog.write("keychain auto-silent disarmed: read took \(String(format: "%.2f", elapsed))s > budget \(silentReadBudget)s")
        } else {
            AppLog.write("keychain read [auto-silent]: succeeded in \(String(format: "%.2f", elapsed))s")
        }
        return credential
    }

    /// 무프롬프트 Keychain 읽기 — no-UI 쿼리라 권한이 없으면 프롬프트 대신 errSecInteractionNotAllowed.
    /// '아직 항상 허용 전'(interactionNotAllowed)도 자동 경로에서는 해제 사유라 로그를 남긴다 —
    /// `mode` 로 호출자를 구분하지 않으면 자동/수동 실패가 같은 문구로 섞여 측정이 안 된다.
    private nonisolated static func readClaudeKeychainSilently(
        mode: String, deadline: Date? = nil) -> OAuthCredentialData.Credential?
    {
        do {
            return try readClaudeKeychain(allowKeychainPrompt: false, deadline: deadline)
        } catch LimitsError.keychainInteractionNotAllowed {
            AppLog.write("keychain read [\(mode)]: interaction not allowed (not approved yet)")
            return nil
        } catch {
            AppLog.write("keychain read [\(mode)] failed: \(error)")
            return nil
        }
    }

    /// 마지막으로 사용한 자격증명의 플랜 정보. accessToken() 이 모든 경로에서 cachedCredential 을
    /// 반환 토큰과 일치시키므로, fetch 가 토큰 취득 직후 호출하면 동일 자격증명 기준이다.
    func planInfo() -> (subscriptionType: String?, rateLimitTier: String?) {
        (cachedCredential?.subscriptionType, cachedCredential?.rateLimitTier)
    }

    func invalidate(removePersistentCache: Bool = false) {
        // 앱 자체 키체인 캐시는 코드서명이 바뀔 때마다(재빌드·실사용자 매 업그레이드) 항목 ACL 이
        // 안 맞아 write/삭제 시 접근 허용 프롬프트를 유발했다(no-UI 로도 억제 안 됨) → 제거.
        // 토큰은 Claude 키체인 무UI 읽기/.credentials.json 로 조용히 재취득한다. 인메모리만 비운다.
        cachedCredential = nil
    }

    // (구) 앱 자체 키체인 OAuth 캐시(read/write/delete)는 제거됨 — 코드서명 변경마다 항목 ACL
    // 불일치로 접근 허용 프롬프트를 유발했다. 토큰은 인메모리 + Claude 키체인 무UI 읽기 +
    // .credentials.json 로 충분히 조용히 취득된다.

    /// 자격증명 파일이 존재하지만 계정 OAuth 가 없는 상태인지(만료는 여기 해당 없음 — 그건 재취득 대상).
    ///
    /// 설정 위치를 옮긴 사용자(`CLAUDE_CONFIG_DIR`)는 판정에서 제외한다. 이 경로는 기본 위치를 하드코딩하는데,
    /// 옮긴 뒤 남은 옛 파일이 `mcpOAuth` 만 담고 있으면 실제로는 로그인된 사용자에게 매 폴링마다 재로그인
    /// 배너를 띄우게 된다. 옮긴 자격증명이 어디 있는지는 확인된 바 없으므로 추측하지 않고 판정을 접는다
    /// (한도는 키체인 경로로 계속 동작한다).
    private nonisolated static func credentialsFileIsAccountOAuthMissing() -> Bool {
        // 프로세스 환경만 본다 — 셸 조회(`shellAwareClaudeConfigDir`)를 부르면 이 자동 폴링 경로가
        // 안내 문구 하나를 고르려고 로그인 셸 spawn(수백 ms~수 초)을 유발하고, 그 동안 토큰 캐시 actor 가
        // 막힌다. 값이 필요한 쪽(사용량 스캔)이 이미 셸 조회를 하므로 여기서 감당할 이유가 없다.
        guard ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.isEmpty ?? true else { return false }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
        guard let data = try? Data(contentsOf: url) else { return false }
        return OAuthCredentialData.isAccountOAuthMissing(data)
    }

    private nonisolated static func readClaudeCredentialsFile(url: URL) throws -> OAuthCredentialData.Credential? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let credential = OAuthCredentialData.credential(from: data), !credential.isExpired else {
            return nil
        }
        return credential
    }

    /// `deadline` 은 **자동 경로 전용**이다(사용자 경로는 nil → 동작 불변).
    /// 한 번의 읽기가 `SecItemCopyMatching` 2회 이상이라, 첫 조회가 블록·거절된 뒤 다음 조회로
    /// 넘어가면 팝업이 2회 뜰 수 있다. 그래서 조회 **사이마다** 기한을 보고 더 진행하지 않는다 —
    /// 전체 경과 시간을 끝나고 재는 것으로는 이미 뜬 두 번째 팝업을 막을 수 없다.
    /// (이것은 **느린** 두 번째 조회만 막는다. 빠르게 성공한 뒤 claudeAiOauth 가 없어
    ///  `continue` 로 다음 계정을 조회하는 경로는 기한을 통과한다 — `accessToken` 의 구멍 (b) 참조.)
    private nonisolated static func readClaudeKeychain(
        allowKeychainPrompt: Bool,
        deadline: Date? = nil) throws -> OAuthCredentialData.Credential
    {
        if KeychainAccessGate.isDisabled {
            throw LimitsError.keychainAccessDisabled
        }
        // 두 단계로 나눈다: ① 계정 목록을 **속성만** 받아 열거 ② 계정별로 데이터를 하나씩 읽기.
        // 한 번에 `kSecMatchLimitAll` + `kSecReturnData` 로 받을 수 없다 — macOS 는 그 조합을
        // errSecParam(-50) 으로 거절하며, 항목 존재 여부·ACL 승인과 무관하게 실패한다(실측).
        // 그래서 이 조합은 "여러 항목 중 고르기"를 아예 불가능하게 만들었다.
        var accounts: [String] = []
        var enumerateStatus = errSecSuccess
        do {
            var item: CFTypeRef?
            let query = OAuthCredentialData.claudeKeychainAccountsQuery(
                allowKeychainPrompt: allowKeychainPrompt)
            enumerateStatus = KeychainReader.copyMatching(query, &item)
            if enumerateStatus == errSecInteractionNotAllowed {
                throw LimitsError.keychainInteractionNotAllowed
            }
            if enumerateStatus == errSecItemNotFound {
                throw LimitsError.keychainUnavailable(enumerateStatus)
            }
            // 자동 경로: 열거가 취소·인증실패로 끝났으면 **여기서 멈춘다.** 사용자 경로는 이 뒤의
            // 폴백 단건 읽기로 넘어가도 되지만(데이터 루프가 #280 로 막아준다), 자동 경로에서
            // 넘어가면 그 폴백 조회가 두 번째 팝업이 된다.
            if deadline != nil, enumerateStatus == errSecUserCanceled || enumerateStatus == errSecAuthFailed {
                throw LimitsError.keychainUnavailable(enumerateStatus)
            }
            if enumerateStatus == errSecSuccess {
                accounts = OAuthCredentialData.prioritizedAccountNames(from: item)
            }
        }

        // 계정 속성을 못 얻으면(구 키체인·속성 미반환) 스코프 없는 단건 읽기로 폴백한다 —
        // 항목이 하나뿐인 흔한 경우는 이 경로로 그대로 동작한다.
        let candidates: [String?] = accounts.isEmpty ? [nil] : accounts.map { $0 }

        var sawAccountOAuthMissing = false
        var lastStatus = enumerateStatus
        for account in candidates {
            // 자동 경로: 직전 조회가 기한을 넘겼으면(= 블록됐으면) 더 조회하지 않는다.
            // 다음 조회가 두 번째 팝업이 될 수 있다.
            if let deadline, Date() >= deadline {
                throw LimitsError.keychainUnavailable(lastStatus)
            }
            var item: CFTypeRef?
            let query = OAuthCredentialData.claudeKeychainDataQuery(
                account: account, allowKeychainPrompt: allowKeychainPrompt)
            let status = KeychainReader.copyMatching(query, &item)
            if status == errSecInteractionNotAllowed {
                throw LimitsError.keychainInteractionNotAllowed
            }
            // 사용자가 시스템 다이얼로그에서 '취소'를 눌렀거나 인증에 실패한 경우,
            // 다음 계정으로 계속 넘어가며 프롬프트 폭탄(Prompt Bombing)을 띄우지 않고 즉시 중단한다(#280).
            if status == errSecUserCanceled || status == errSecAuthFailed {
                throw LimitsError.keychainUnavailable(status)
            }
            lastStatus = status
            guard status == errSecSuccess, let data = item as? Data else { continue }
            // 여러 항목(예: acct="unknown" MCP 전용 + acct="<user>" 계정 토큰) 중
            // 유효한 claudeAiOauth 계정 토큰이 있는 자격증명을 먼저 찾는다.
            if let credential = OAuthCredentialData.credential(from: data) {
                return credential
            }
            if OAuthCredentialData.isAccountOAuthMissing(data) { sawAccountOAuthMissing = true }
        }

        // 읽어낸 데이터가 하나도 없으면 자격증명 문제가 아니라 키체인 접근 문제다.
        guard lastStatus == errSecSuccess || sawAccountOAuthMissing else {
            throw LimitsError.keychainUnavailable(lastStatus)
        }
        // 항목은 있는데 계정 OAuth 만 없는 상태(MCP OAuth 전용)는 재로그인 안내 대상이라 구분한다.
        throw sawAccountOAuthMissing
            ? LimitsError.credentialMissingAccountOAuth
            : LimitsError.credentialFormat
    }
}

enum OAuthCredentialData {
    static let claudeKeychainService = "Claude Code-credentials"

    /// 계정 열거용 쿼리 — **데이터를 요청하지 않는다.**
    ///
    /// `kSecMatchLimitAll` 은 `kSecReturnData` 와 함께 쓸 수 없다. macOS 는 그 조합을
    /// errSecParam(-50) 으로 거절하는데, 이건 항목이 없어서가 아니라 파라미터가 무효라서라
    /// ACL 승인이나 항목 존재 여부로는 우회되지 않는다. 속성만 받아 계정 이름을 얻고,
    /// 데이터는 `claudeKeychainDataQuery` 로 계정별 단건 조회한다.
    /// 가드: `testAllItemsQueryNeverAsksForDataAndIsAcceptedBySecurityFramework`.
    static func claudeKeychainAccountsQuery(allowKeychainPrompt: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: claudeKeychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        if !allowKeychainPrompt { KeychainNoUIQuery.apply(to: &query) }
        return query
    }

    /// 자격증명 데이터 단건 조회 — `kSecMatchLimitOne` 고정.
    /// `account` 가 nil 이면 서비스 전체에서 한 건(계정 속성을 못 얻은 폴백 경로).
    static func claudeKeychainDataQuery(account: String?, allowKeychainPrompt: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: claudeKeychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        if !allowKeychainPrompt { KeychainNoUIQuery.apply(to: &query) }
        return query
    }

    /// 속성 조회 결과에서 `acct` 목록을 뽑는다(순서 유지, 중복 제거, 공백 트림).
    static func accountNames(from item: Any?) -> [String] {
        let rows: [[String: Any]]
        if let array = item as? [[String: Any]] { rows = array }
        else if let one = item as? [String: Any] { rows = [one] }
        else { return [] }
        var seen = Set<String>()
        return rows.compactMap {
            ($0[kSecAttrAccount as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 속성 조회 결과에서 `acct` 목록을 뽑고, 사용자 계정 토큰을 담고 있을 확률이 높은 순서로 정렬한다.
    ///
    /// 왜 필요한가: Claude Code 는 사용자 계정 OAuth 를 주로 현재 Mac 로그인 사용자명(`NSUserName()`)으로 저장하고,
    /// MCP OAuth 등은 `acct="unknown"` 등으로 별도 저장한다. 키체인이 반환한 순서 그대로 조회하면
    /// MCP 전용 항목(`unknown`)을 먼저 열람하느라 불필요한 시스템 암호 프롬프트가 발생하고,
    /// 이어서 실제 계정 항목을 열람할 때 두 번째 암호 프롬프트를 또 띄우게 된다(#280).
    ///
    /// 우선순위:
    /// 1. 현재 Mac 로그인 사용자명과 일치하는 계정 (대소문자 무시, 단 'unknown' 제외)
    /// 2. 유효한 이메일 주소 형식(`user@domain.tld`) 계정
    /// 3. "unknown"이 아닌 일반 계정
    /// 4. "unknown", "none" 등 MCP/플레이스홀더 계정
    /// 같은 우선순위 내에서는 기존 열거 순서를 보존(stable)한다.
    static func prioritizedAccountNames(
        from item: Any?,
        currentUserName: String = NSUserName()
    ) -> [String] {
        let names = accountNames(from: item)
        guard names.count > 1 else { return names }
        let trimmedUser = currentUserName.trimmingCharacters(in: .whitespacesAndNewlines)
        return names.enumerated().sorted { first, second in
            let p1 = priority(for: first.element, currentUser: trimmedUser)
            let p2 = priority(for: second.element, currentUser: trimmedUser)
            if p1 != p2 {
                return p1 < p2
            }
            return first.offset < second.offset
        }.map(\.element)
    }

    private static func priority(for account: String, currentUser: String) -> Int {
        let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 4 }
        let lower = trimmed.lowercased()

        // 1. unknown, none 등 명백한 플레이스홀더는 시스템 유저명이 'unknown'이어도 항상 최하위 고정
        if lower == "unknown" || lower == "none" {
            return 3
        }

        // 2. Mac 현재 로그인 유저명 (단, 유저명이 unknown인 환경은 예외)
        let lowerUser = currentUser.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerUser.isEmpty && lowerUser != "unknown" && lower == lowerUser {
            return 0
        }

        // 3. 실제 이메일 형식 (도메인 온점 포함, 선/후행 @ 제외)
        if lower.contains("@") && lower.contains(".") && !lower.hasPrefix("@") && !lower.hasSuffix("@") {
            return 1
        }

        return 2
    }


    struct Credential {
        let accessToken: String
        let expiresAt: Date?
        let data: Data
        /// 구독 등급(max/pro/free)과 rate limit 티어(default_claude_max_20x 등) — 플랜 표시용.
        let subscriptionType: String?
        let rateLimitTier: String?

        var isExpired: Bool {
            guard let expiresAt else { return false }
            return expiresAt <= Date().addingTimeInterval(60)
        }
    }

    /// JSON 은 멀쩡한데 `claudeAiOauth` 만 없는 상태인지. Claude Code 2.1.x 의 자격증명 항목이
    /// MCP 서버 OAuth(`mcpOAuth`) 상태만 담고 계정 토큰은 안 담는 경우가 있어, 이때는 파싱 실패를
    /// "형식 오류"가 아니라 "재로그인 필요"로 안내해야 한다.
    /// (JSON 자체가 깨진 경우는 여기 해당하지 않는다 — 그건 형식 오류다.)
    ///
    /// `json["claudeAiOauth"] == nil` 로 검사하면 안 된다. 명시적 JSON `null` 은 `NSNull` 로 디코드돼
    /// `!= nil` 이 참이 되므로, 로그아웃 상태(`"claudeAiOauth": null`)를 "값 있음"으로 오판해 재로그인
    /// 안내 대신 "자격증명 없음"을 띄운다. 딕셔너리로 캐스팅되는지로 판단한다.
    static func isAccountOAuthMissing(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (json["claudeAiOauth"] as? [String: Any]) == nil
    }

    static func credential(from data: Data) -> Credential? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let oauth = json["claudeAiOauth"] as? [String: Any],
            let token = oauth["accessToken"] as? String, !token.isEmpty
        else {
            return nil
        }
        return Credential(
            accessToken: token,
            expiresAt: expiresAt(from: oauth["expiresAt"]),
            data: data,
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String)
    }

    private static func expiresAt(from raw: Any?) -> Date? {
        let value: Double?
        switch raw {
        case let raw as Double:
            value = raw
        case let raw as Int:
            value = Double(raw)
        case let raw as Int64:
            value = Double(raw)
        case let raw as String:
            value = Double(raw)
        default:
            value = nil
        }
        guard let value, value > 0 else { return nil }
        let seconds = value > 10_000_000_000 ? value / 1000 : value
        return Date(timeIntervalSince1970: seconds)
    }
}

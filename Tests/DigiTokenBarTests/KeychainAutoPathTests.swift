import XCTest
@testable import DigiTokenBar

/// 회귀 가드: 자동 경로(`allowKeychainPrompt: false`)가 Keychain 을 조회해도 되는 조건은
/// **셋 다 참일 때뿐**이다 — ① 게이트 비활성 아님 ② 기본 키체인 잠기지 않음 ③ 무장 상태.
/// 하나라도 어긋나면 조회는 0회여야 한다. no-UI 쿼리(`kSecUseAuthenticationUIFail`/`LAContext`)로도
/// 잠긴·미승인 login 키체인의 '암호 입력' 다이얼로그는 억제되지 않기 때문이다 —
/// 실측: 캐시 만료 폴 도중 `SecItemCopyMatching` 이 13초간 블록하며 팝업을 띄웠다(#210).
///
/// 2026-12-23 에 "자동 경로는 **무조건** 0회" 에서 위 조건부로 좁혔다. 이유: Claude Code 가
/// 이제 Keychain 만 갱신해 `~/.claude/.credentials.json` 의 토큰이 49일째 만료 상태였고,
/// 그래서 자동 경로에 무프롬프트 토큰 공급원이 하나도 없어 사용자가 하루 서너 번 갱신을 눌러야 했다.
/// 무장(직전 사용자 동작에서 **무프롬프트** 읽기가 **예산 안에** 성공)은 "이 코드 신원은 이미
/// '항상 허용'을 받았다" 는 증거로 쓰인다. 경과 시간을 함께 보는 이유: 억제가 안 되는 환경이면
/// 무프롬프트 "성공"이 실은 다이얼로그를 띄워 사용자가 누른 것일 수 있고, 그게 '한 번만 허용'이면
/// 무장이 부당하게 선다. 사람이 다이얼로그를 처리하는 데는 **보통** 예산보다 오래 걸린다 —
/// 상한이 아니라 정황 신호다(2초 안에 치워진 '한 번만 허용'은 구분되지 않는다).
///
/// ⚠ "최악의 경우 팝업 1회" 는 **다이얼로그가 예산보다 오래 걸릴 때만** 성립한다.
/// 2초 안에 치워진 다이얼로그와 다계정 `continue` 경로는 남아 있다 — `OAuthLimitsProvider`
/// 의 `accessToken` 주석 (a)(b) 참조. 이 테스트들이 그 두 구멍을 덮는다고 읽지 말 것.
///
/// 왜 store 쪽 가드로는 부족한가: `UsageStoreTests.testAutoRefreshUsesNoPromptPathManualUsesPromptPath`
/// 는 store 가 **넘기는 플래그 값**만 본다. 자동 경로에 `false` 를 올바르게 넘기면서 프로바이더
/// 안에서 무조건 키체인을 읽는 구현은 그 가드를 통과한다(#210 이 그렇게 들어왔다 — 스위트 초록,
/// 실측 조회 2회/폴). 이 테스트는 프로바이더 쪽 계약을 조회 횟수로 센다.
///
/// 프로바이더가 늘면 `automaticProbes` 에 한 줄 추가한다.
final class KeychainAutoPathTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptb-keychain-auto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        KeychainReader.resetQueryCountForTesting()
    }

    override func tearDownWithError() throws {
        KeychainReader.copyMatchingForTesting = nil
        KeychainLockState.isUnlockedForTesting = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    /// 비무장 자동 경로는 조회 0회. 프로바이더를 기본 생성자로 만들면 무장은 false 다
    /// (무장은 사용자 동작 경로에서만 세워진다) — 즉 이게 앱 기동 직후의 상태다.
    func testUnarmedAutomaticPathNeverQueriesTheKeychain() async {
        // 게이트가 켜져 있으면 조회 전에 throw 되어 이 테스트는 구조상 실패할 수 없다.
        // 강제로 내려서 "가드가 있어서 0" 과 "게이트가 막아서 0" 을 구분한다.
        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }
        // 잠금도 열린 것으로 고정한다 — "잠겨서 0" 과도 구분해야 무장 조건만 남는다.
        KeychainLockState.isUnlockedForTesting = { true }
        defer { KeychainLockState.isUnlockedForTesting = nil }
        // 스텁을 먼저 깐다. `claude_code` 프로브는 `.shared` 캐시를 쓰므로 스텁이 없으면 가드가
        // 깨졌을 때 **실제 키체인**을 조회한다(뮤테이션 검증 때 2회 실조회 관측).
        installKeychainToken("token-from-keychain")
        defer { KeychainReader.copyMatchingForTesting = nil }

        for probe in Self.automaticProbes {
            KeychainReader.resetQueryCountForTesting()
            await probe.run()
            XCTAssertEqual(
                KeychainReader.queryCount, 0,
                """
                \(probe.name): 비무장 자동 폴링이 Keychain 을 \(KeychainReader.queryCount)회 조회했다. \
                무장 전 자동 경로는 파일 크리덴셜·캐시로만 답하고, 없으면 stale 로 두어야 한다 — \
                키체인 조회는 사용자가 갱신을 누른 경로(allowKeychainPrompt: true)이거나 \
                그 경로에서 무프롬프트 읽기가 성공해 무장된 뒤에만.
                """)
        }
    }

    /// 무장돼 있어도 **키체인이 잠겨 있으면** 조회 0회. 잠긴 키체인에 대고 no-UI 로 읽으면
    /// 억제되지 않는 암호 다이얼로그가 뜬다 — 이게 #210 의 13초 블록 그 자체다.
    /// (실제 login 키체인을 잠그지 않는다. 주입으로만 재현한다.)
    func testArmedAutomaticPathSkipsWhenKeychainIsLocked() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)
        installKeychainToken("token-from-keychain")

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }
        KeychainLockState.isUnlockedForTesting = { false }   // ← 유일하게 거짓인 조건

        KeychainReader.resetQueryCountForTesting()
        _ = try? await cache.accessToken(allowKeychainPrompt: false)

        XCTAssertEqual(
            KeychainReader.queryCount, 0,
            "잠긴 키체인은 무장 상태여도 조회하면 안 된다 — no-UI 쿼리로도 암호 다이얼로그가 억제되지 않는다")
        let stillArmed = await cache.isArmedForTesting()
        XCTAssertTrue(
            stillArmed,
            "잠금은 일시적이다. 여기서 해제하면 사용자가 잠금을 풀어도 자동 경로가 재개되지 않는다")
    }

    /// 무장돼 있어도 **게이트가 켜져 있으면** 조회 0회. 사용자가 끈 기능을 자동 경로가 되살리면 안 된다.
    func testArmedAutomaticPathSkipsWhenGateIsDisabled() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)
        installKeychainToken("token-from-keychain")
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = true        // ← 유일하게 거짓인 조건
        defer { KeychainAccessGate.isDisabled = savedGate }

        KeychainReader.resetQueryCountForTesting()
        _ = try? await cache.accessToken(allowKeychainPrompt: false)

        XCTAssertEqual(KeychainReader.queryCount, 0, "게이트가 켜졌으면 자동 경로도 키체인을 열면 안 된다")
        // 조회 0회만 보면 무장 조건에서 게이트 검사를 지우는 뮤테이션이 살아남는다 —
        // readClaudeKeychain 안쪽 게이트가 조회 전에 throw 하므로 queryCount 는 그대로 0 이다.
        // 그 경우 "읽기 실패" 로 해제까지 되어 사용자가 게이트를 다시 꺼도 자동 경로가 죽어 있다.
        let armed = await cache.isArmedForTesting()
        XCTAssertTrue(armed, "게이트는 읽기 실패가 아니다 — 무장은 유지돼야 사용자가 게이트를 되켰을 때 자동 경로가 산다")
    }

    /// 세 조건이 모두 참이면 자동 경로가 **읽는다**. 이게 이번 수정의 본체다 —
    /// 이 단언이 없으면 위의 0회 단언들은 "아무도 안 읽는다" 로도 만족되어 무엇도 지키지 않는다.
    func testArmedAutomaticPathReadsTheKeychain() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)
        installKeychainToken("token-from-keychain")
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        KeychainReader.resetQueryCountForTesting()
        let token = try await cache.accessToken(allowKeychainPrompt: false)

        XCTAssertEqual(
            token, "token-from-keychain",
            "무장된 자동 경로는 키체인 토큰을 돌려줘야 한다 — 이게 없으면 갱신 버튼을 하루 서너 번 눌러야 한다")
        XCTAssertGreaterThan(KeychainReader.queryCount, 0, "무장 자동 경로는 실제로 키체인을 조회해야 한다")
    }

    /// 자동 읽기가 실패하면 즉시 해제하고, 다음 주기에는 조회하지 않는다 —
    /// 팝업 상한의 계약(다이얼로그가 예산보다 오래 걸리는 경우에 한해 1회)이 기대는 지점이다.
    func testFailedAutomaticReadDisarmsAndStopsQuerying() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)
        KeychainLockState.isUnlockedForTesting = { true }
        // 승인 전 상태를 흉내낸다 — no-UI 쿼리는 프롬프트 대신 이 상태를 돌려준다.
        KeychainReader.copyMatchingForTesting = { _, _ in errSecInteractionNotAllowed }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        KeychainReader.resetQueryCountForTesting()
        _ = try? await cache.accessToken(allowKeychainPrompt: false)
        XCTAssertGreaterThan(KeychainReader.queryCount, 0, "첫 시도는 조회해야 실패를 관측할 수 있다")
        let armedAfterFailure = await cache.isArmedForTesting()
        XCTAssertFalse(armedAfterFailure, "실패한 자동 읽기는 즉시 무장을 해제해야 한다")

        // 두 번째 주기: 해제됐으므로 조회 0회.
        KeychainReader.resetQueryCountForTesting()
        _ = try? await cache.accessToken(allowKeychainPrompt: false)
        XCTAssertEqual(
            KeychainReader.queryCount, 0,
            "해제 후에는 다음 사용자 동작까지 자동 읽기를 하지 않는다 — 안 그러면 매 주기 팝업이 뜬다")
    }

    /// 자동 경로의 만료 토큰 거부. 파일 경로는 `!credential.isExpired` 로 거르는데 키체인 경로엔
    /// 그 필터가 없었다 — 만료 토큰을 보내면 401 이 나고 거짓 "인증 만료" 배너가 뜬다.
    ///
    /// **무장은 유지해야 한다**: 캐시는 만료 60초 전에 미리 만료 처리하므로, Claude Code 가 아직
    /// 토큰을 회전시키지 않은 정상 구간이 존재한다. 여기서 해제하면 첫 만료 한 번에 자동 경로가
    /// 죽어 버튼 누르기로 되돌아간다. 회전 후 다음 주기가 사용자 동작 **없이** 새 토큰을 집어야 한다.
    func testAutomaticPathRejectsExpiredKeychainTokenButStaysArmed() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        installKeychainToken("expired-token", expiresIn: -3600)
        KeychainReader.resetQueryCountForTesting()
        var thrown = false
        do {
            _ = try await cache.accessToken(allowKeychainPrompt: false)
        } catch {
            thrown = true   // 어떤 오류인지는 단언하지 않는다 — 판정이 실제 홈 디렉토리를 읽는다.
        }
        XCTAssertTrue(thrown, "만료된 키체인 토큰은 자동 경로에서 거부돼야 한다(401 → 거짓 만료 배너 방지)")
        let stillArmed = await cache.isArmedForTesting()
        XCTAssertTrue(stillArmed, "만료는 읽기 실패가 아니다 — 해제하면 첫 만료에 자동 경로가 죽는다")

        // Claude Code 가 토큰을 회전시킨 뒤: 사용자 동작 없이 다음 주기가 집어야 한다.
        installKeychainToken("rotated-token")
        let token = try await cache.accessToken(allowKeychainPrompt: false)
        XCTAssertEqual(
            token, "rotated-token",
            "회전된 토큰은 갱신 버튼 없이 다음 자동 주기가 집어야 한다 — 이 기대가 이번 수정의 목적이다")
    }

    /// 사용자 동작 경로는 반대로 키체인을 **읽어야** 한다. 이게 없으면 위 0회 단언들이
    /// "아무도 키체인을 안 읽는다" 로도 만족되어 무엇도 지키지 않는다.
    func testManualPathDoesQueryTheKeychain() async {
        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        KeychainReader.resetQueryCountForTesting()
        let emptyFileCache = AntigravityTokenCache(tokenFileURLs: [])
        _ = try? await AntigravityRateLimitsProvider(tokenCache: emptyFileCache).fetch(allowKeychainPrompt: true)
        XCTAssertGreaterThan(
            KeychainReader.queryCount, 0,
            "사용자 갱신 경로는 키체인을 읽어야 한다 — 0 이면 위 자동경로 단언이 공허해진다")
    }

    /// 사용자 동작에서 **무프롬프트** 읽기가 성공하면 무장한다. 이게 무장의 유일한 프로덕션 진입점이다.
    func testUserActionSilentReadArmsTheAutomaticPath() async throws {
        let cache = makeCache()
        installKeychainToken("token-from-keychain")
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        let armedBefore = await cache.isArmedForTesting()
        XCTAssertFalse(armedBefore, "기동 직후는 비무장이어야 한다")

        _ = try await cache.accessToken(allowKeychainPrompt: true)

        let armedAfter = await cache.isArmedForTesting()
        XCTAssertTrue(
            armedAfter,
            "사용자 경로의 무프롬프트 읽기 성공은 '이 코드 신원은 이미 항상 허용을 받았다'는 증거다 → 무장")
    }

    /// 예산이 이미 지났으면 **조회를 1회만** 하고 멈춘다. 한 번의 읽기는 조회 2회 이상이라
    /// (계정 열거 + 데이터), 첫 조회가 블록된 뒤 다음 조회로 넘어가면 그게 두 번째 팝업이 된다.
    /// 느린 두 번째 조회를 막으려면 조회 **사이에서** 끊어야 한다 — 끝나고 경과 시간을 재는
    /// 것으로는 이미 뜬 팝업을 되돌릴 수 없다.
    func testExpiredBudgetStopsAfterTheFirstQuery() async throws {
        let cache = makeCache(silentReadBudget: -1)   // 생성 즉시 기한 경과
        await cache.setArmedForTesting(true)
        installKeychainToken("token-from-keychain")
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        KeychainReader.resetQueryCountForTesting()
        var thrown = false
        do { _ = try await cache.accessToken(allowKeychainPrompt: false) } catch { thrown = true }

        XCTAssertTrue(thrown, "기한을 넘긴 읽기는 토큰을 돌려주면 안 된다")
        XCTAssertEqual(
            KeychainReader.queryCount, 1,
            "기한 초과 후 두 번째 조회로 넘어가면 그게 두 번째 팝업이다 — 열거 1회에서 멈춰야 한다")
        let armed = await cache.isArmedForTesting()
        XCTAssertFalse(armed, "읽기가 실패로 끝났으므로 해제돼야 한다")
    }

    /// 읽기는 성공했지만 예산을 넘겼다 → 값은 쓰되 다음 주기는 시도하지 않는다.
    /// (블록됐다는 뜻이므로 매 주기 13초씩 멈추게 둘 수 없다 — #210 의 증상 그 자체.)
    func testSlowButSuccessfulReadUsesTheTokenThenDisarms() async throws {
        let cache = makeCache(silentReadBudget: 0.2)
        await cache.setArmedForTesting(true)
        // 데이터 조회에서만 느리게 — 열거는 기한 안에 끝나야 루프까지 도달한다.
        installKeychainToken("slow-token", slowDataQuery: 0.3)
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        let token = try await cache.accessToken(allowKeychainPrompt: false)
        XCTAssertEqual(token, "slow-token", "이미 얻은 값은 버리지 않는다")
        let armed = await cache.isArmedForTesting()
        XCTAssertFalse(armed, "예산 초과는 블록됐다는 신호다 — 다음 주기를 시도하면 안 된다")
    }

    /// 열거가 '취소'/인증실패로 끝나면 자동 경로는 **거기서 멈춘다.** 사용자 경로는 폴백 단건
    /// 읽기로 넘어가도 되지만(데이터 루프가 #280 로 막는다), 자동 경로가 넘어가면 그 폴백이
    /// 두 번째 팝업이 된다.
    ///
    /// **두 상태를 모두 돈다.** 하나만 보면 `|| enumerateStatus == errSecAuthFailed` 절반을 지우는
    /// 뮤테이션이 살아남는다 — 인증 실패로 끝난 열거도 같은 두 번째 팝업을 만든다.
    func testCanceledEnumerationDoesNotFallThroughToASecondQuery() async throws {
        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        for status in [errSecUserCanceled, errSecAuthFailed] {
            let cache = makeCache()          // 상태마다 새 캐시 — 앞 회차의 해제가 넘어오면 안 된다
            await cache.setArmedForTesting(true)
            KeychainLockState.isUnlockedForTesting = { true }
            KeychainReader.copyMatchingForTesting = { _, _ in status }

            KeychainReader.resetQueryCountForTesting()
            _ = try? await cache.accessToken(allowKeychainPrompt: false)

            XCTAssertEqual(
                KeychainReader.queryCount, 1,
                "열거가 \(status) 로 끝난 뒤의 폴백 조회는 두 번째 팝업이다 — 자동 경로는 열거에서 끝나야 한다")
            let armed = await cache.isArmedForTesting()
            XCTAssertFalse(armed, "\(status) 로 끝난 자동 읽기는 해제돼야 한다")
        }
    }

    /// 프롬프트로 성공한 뒤의 **무프롬프트 재읽기**. 사용자가 '항상 허용'을 눌렀다면 바로 지금
    /// 무프롬프트 읽기가 성공하므로 그때 무장한다. 이 재읽기가 없으면 사용자가 '항상 허용'을 눌러도
    /// 다음 자동 주기가 또 실패해 버튼을 다시 눌러야 한다 — 증상이 그대로 남는다.
    func testPostPromptSilentRereadArmsTheAutomaticPath() async throws {
        let cache = makeCache()
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        // '항상 허용' 직전: 무프롬프트는 거절되고 프롬프트 동반만 성공한다.
        // 그 뒤 사용자가 허용을 누른 것으로 보고 무프롬프트도 열어준다.
        let approved = Approval()
        installKeychainToken(
            "token-from-keychain",
            silentAllowed: { approved.isApproved },
            onPromptedRead: { approved.isApproved = true })

        _ = try await cache.accessToken(allowKeychainPrompt: true)

        let armed = await cache.isArmedForTesting()
        XCTAssertTrue(
            armed,
            "프롬프트 성공 후 무프롬프트 재읽기가 통하면 무장해야 한다 — 없으면 '항상 허용'을 눌러도 다음 주기가 실패한다")
    }

    /// 프롬프트가 취소되거나 '한 번만 허용'이면 재읽기가 실패한다 → 무장하지 않는다.
    /// 여기서 무장하면 다음 자동 주기가 팝업을 띄운다(막으려던 바로 그 증상).
    func testAllowOnceDoesNotArmTheAutomaticPath() async throws {
        let cache = makeCache()
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        // 무프롬프트는 끝까지 거절 — '한 번만 허용' 의 관측 가능한 형태다.
        installKeychainToken("token-from-keychain", silentAllowed: { false })

        _ = try await cache.accessToken(allowKeychainPrompt: true)

        let armed = await cache.isArmedForTesting()
        XCTAssertFalse(
            armed, "'한 번만 허용'은 무장 근거가 아니다 — 무장하면 다음 자동 주기가 팝업을 띄운다")
    }

    /// **무장은 예산 안에 끝난 읽기만 세운다.** 무프롬프트 "성공"이 느렸다면 다이얼로그가 떠서
    /// 사용자가 누른 정황이고, 그게 '한 번만 허용'이면 다음 자동 주기가 팝업을 띄운다 — 막으려던 증상.
    /// 동시에 **토큰은 돌려줘야 한다**: `user-silent` 에 기한을 넘겨 nil 로 끝내면 호출부가 프롬프트
    /// 동반 읽기로 떨어져 다이얼로그가 오히려 한 번 더 뜬다. `queryCount == 2` 가 그걸 잡는다.
    func testSlowUserSilentReadReturnsTheTokenButDoesNotArm() async throws {
        // 실지연으로 초과시킨다. budget: -1 로는 elapsed≈0 도 초과로 판정돼 측정 시작점이
        // 어디든(읽기 앞이든 뒤든) 테스트가 통과한다 — 가드가 무단언이 된다.
        let cache = makeCache(silentReadBudget: 0.2)
        await cache.setArmedForTesting(true)          // 무장으로 시작 → '유지' 가 아니라 '세우지 않음' 을 본다
        installKeychainToken("token-from-keychain", slowDataQuery: 0.5)
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        KeychainReader.resetQueryCountForTesting()
        let token = try await cache.accessToken(allowKeychainPrompt: true)

        XCTAssertEqual(token, "token-from-keychain", "느려도 값은 얻었으니 사용자에게 돌려줘야 한다")
        XCTAssertEqual(
            KeychainReader.queryCount, 2,
            "user-silent 는 열거+데이터 2회로 끝나야 한다 — 더 많으면 기한 때문에 프롬프트 동반 읽기로 떨어진 것이다")
        let armed = await cache.isArmedForTesting()
        XCTAssertFalse(
            armed,
            "예산을 넘긴 무프롬프트 성공은 다이얼로그 정황이다 — 무장하면 다음 자동 주기가 팝업을 띄운다")
    }

    /// 프롬프트 뒤의 재읽기도 같은 시간 기준을 받는다. 느린 재읽기 성공은 '항상 허용' 의 증거가 아니다.
    func testSlowPostPromptRereadDoesNotArm() async throws {
        let cache = makeCache(silentReadBudget: -1)
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        // 프롬프트 동반 읽기가 승인을 열어주므로 재읽기는 성공한다 — 단, 예산 초과로 판정된다.
        let approved = Approval()
        installKeychainToken(
            "token-from-keychain",
            silentAllowed: { approved.isApproved },
            onPromptedRead: { approved.isApproved = true })

        let token = try await cache.accessToken(allowKeychainPrompt: true)

        XCTAssertEqual(token, "token-from-keychain", "프롬프트로 얻은 토큰은 그대로 쓴다")
        let armed = await cache.isArmedForTesting()
        XCTAssertFalse(armed, "느린 재읽기 성공은 '항상 허용' 의 증거가 아니다")
    }

    /// 사용자 경로 **진입 시 해제**가 없으면 취소된 프롬프트 뒤에 옛 무장이 남는다 →
    /// 다음 자동 주기가 승인 없는 상태로 키체인을 열어 팝업을 띄운다.
    func testCanceledUserPromptClearsAnyPriorArming() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)    // 이전 사용자 동작에서 무장된 상태(무장은 인메모리다)
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        // 무프롬프트는 미승인, 프롬프트는 사용자가 취소 → 읽기는 실패로 끝난다.
        KeychainReader.copyMatchingForTesting = { query, _ in
            query[kSecUseAuthenticationUI as String] != nil ? errSecInteractionNotAllowed : errSecUserCanceled
        }

        do {
            _ = try await cache.accessToken(allowKeychainPrompt: true)
            XCTFail("취소된 프롬프트는 토큰을 주지 않는다")
        } catch {
            // 기대한 실패
        }

        let armed = await cache.isArmedForTesting()
        XCTAssertFalse(
            armed,
            "취소된 사용자 동작 뒤에 옛 무장이 남으면 다음 자동 주기가 미승인 상태로 키체인을 연다")
    }

    /// `invalidate()` 는 **무장을 건드리지 않는다.** 캐시 무효화는 "토큰을 다시 읽어라" 이지
    /// "이 코드 신원의 승인이 취소됐다" 가 아니다. 여기서 해제하면 #300 계정 전환이나 401 뒤의
    /// 자동 재취득이 매번 사용자 버튼을 요구하게 된다.
    func testInvalidateKeepsTheArmingSoTheAutomaticPathCanRefetch() async throws {
        let cache = makeCache()
        await cache.setArmedForTesting(true)
        installKeychainToken("token-from-keychain")
        KeychainLockState.isUnlockedForTesting = { true }

        let savedGate = KeychainAccessGate.isDisabled
        KeychainAccessGate.isDisabled = false
        defer { KeychainAccessGate.isDisabled = savedGate }

        await cache.invalidate()

        let armed = await cache.isArmedForTesting()
        XCTAssertTrue(armed, "캐시 무효화는 승인 취소가 아니다 — 해제하면 자동 재취득이 버튼을 요구한다")

        // 무장이 살아 있다는 건 플래그가 아니라 **동작**으로 확인한다.
        KeychainReader.resetQueryCountForTesting()
        let token = try await cache.accessToken(allowKeychainPrompt: false, bypassCache: true)
        XCTAssertEqual(token, "token-from-keychain", "무효화 뒤의 자동 경로는 사용자 동작 없이 다시 읽어야 한다")
        XCTAssertGreaterThan(KeychainReader.queryCount, 0, "실제로 키체인을 조회해야 한다")
    }

    // MARK: helpers

    /// 승인 상태를 스텁 클로저 사이에서 공유한다(스텁은 값 캡처라 var 로는 전달되지 않는다).
    private final class Approval: @unchecked Sendable {
        var isApproved = false
    }

    /// 파일 크리덴셜이 **없는** 캐시 — 있으면 파일이 먼저 답해서 키체인 경로에 도달하지 않는다.
    /// `.shared` 나 `fetch()` 를 쓰지 않는다(네트워크·실제 홈 디렉토리).
    private func makeCache(silentReadBudget: TimeInterval = 2.0) -> OAuthAccessTokenCache {
        OAuthAccessTokenCache(
            credentialsFileURL: tempDir.appendingPathComponent("absent-credentials.json"),
            silentReadBudget: silentReadBudget)
    }

    /// 키체인 항목 주입. `allowKeychainPrompt: true` 경로를 태우기 전에 **반드시** 설치한다 —
    /// 없으면 실제 시스템 다이얼로그가 뜬다.
    ///
    /// `silentAllowed` 가 거짓을 돌려주면 **무프롬프트 쿼리만** errSecInteractionNotAllowed 로 거절한다
    /// (= 아직 '항상 허용' 전). 무프롬프트 여부는 `KeychainNoUIQuery` 가 심는
    /// `kSecUseAuthenticationUI` 키의 존재로 판별한다 — 프로덕션이 실제로 쓰는 신호다.
    /// `slowDataQuery` 는 **데이터 조회에서만** 그만큼 지연한다(열거는 기한 안에 끝나야
    /// 데이터 루프까지 도달한다 — 블록된 읽기를 `sleep` 없이 재현하는 유일한 지점).
    private func installKeychainToken(
        _ token: String,
        expiresIn: TimeInterval = 3600,
        silentAllowed: (@Sendable () -> Bool)? = nil,
        onPromptedRead: (@Sendable () -> Void)? = nil,
        slowDataQuery: TimeInterval? = nil
    ) {
        let expiresAt = Int(Date().addingTimeInterval(expiresIn).timeIntervalSince1970)
        let json = """
        {"claudeAiOauth":{"accessToken":"\(token)","expiresAt":\(expiresAt),"subscriptionType":"max"}}
        """
        let data = Data(json.utf8)
        KeychainReader.copyMatchingForTesting = { query, result in
            let isSilent = query[kSecUseAuthenticationUI as String] != nil
            if isSilent, let silentAllowed, !silentAllowed() {
                return errSecInteractionNotAllowed
            }
            if !isSilent { onPromptedRead?() }
            if (query[kSecReturnData as String] as? Bool) == true {
                if let slowDataQuery { Thread.sleep(forTimeInterval: slowDataQuery) }
                result = data as CFData
                return errSecSuccess
            }
            if (query[kSecReturnAttributes as String] as? Bool) == true {
                result = [[kSecAttrAccount as String: "hello@example.com"]] as CFArray
                return errSecSuccess
            }
            return errSecItemNotFound
        }
    }

    private struct Probe {
        let name: String
        let run: @Sendable () async -> Void
    }

    private static let automaticProbes: [Probe] = [
        Probe(name: "claude_code") {
            _ = try? await OAuthLimitsProvider().fetch(allowKeychainPrompt: false)
        },
        Probe(name: "antigravity") {
            _ = try? await AntigravityRateLimitsProvider().fetch(allowKeychainPrompt: false)
        },
    ]
}

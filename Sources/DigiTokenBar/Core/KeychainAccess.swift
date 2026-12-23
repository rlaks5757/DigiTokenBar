import Foundation

#if os(macOS)
import Darwin
import LocalAuthentication
import Security

enum KeychainAccessGate {
    /// 프로세스 전역 게이트(메모리) — 기동 시 저장값으로 1회 시드하고, 영속은
    /// UsageStore.disableKeychainAccess(didSet)가 전담한다. UserDefaults.standard 에
    /// 직접 쓰던 이전 구현은 테스트 실행이 실제 사용자 설정을 오염시켰다.
    /// (Bool 단일 플래그 — MainActor 쓰기/actor 읽기의 경합은 무해)
    nonisolated(unsafe) static var isDisabled: Bool =
        UserDefaults.standard.bool(forKey: "disableKeychainAccess")
}

/// 모든 Keychain 조회의 단일 통로.
///
/// `allowKeychainPrompt: false` 는 기본적으로 **"Keychain 을 아예 조회하지 않는다"** 는 계약이다 —
/// no-UI 쿼리로도 잠긴·미승인 login 키체인의 암호 다이얼로그는 억제되지 않기 때문이다
/// (`OAuthLimitsProvider` 의 실측: 13초 블록 + 팝업).
///
/// 단 하나의 예외가 **무장(arm)된 자동 경로**다 — 직전 사용자 동작에서 무프롬프트 읽기가
/// **시간 예산 안에** 성공했고(느린 성공은 다이얼로그 정황이라 무장시키지 않는다),
/// 게이트가 켜져 있지 않으며, 키체인이 잠겨 있지 않음이 `KeychainLockState` 로 확인된 경우에만
/// 자동 폴링이 무프롬프트로 읽는다(`OAuthAccessTokenCache` 참조). 그 셋 중 하나라도 어긋나면
/// 조회는 여전히 0회여야 한다.
///
/// 그 계약을 규약이 아니라 가드로 만들려면 조회 횟수를 셀 수 있어야 한다. 프로바이더가
/// `SecItemCopyMatching` 을 각자 직접 부르면 "비무장 자동 경로는 0회" 를 행동으로 검증할 방법이 없고,
/// 실제로 그 틈으로 자동 폴링이 키체인을 읽는 구현이 스위트 초록인 채 들어왔다(#210).
enum KeychainReader {
    nonisolated(unsafe) private(set) static var queryCount = 0
    /// 테스트가 Keychain 항목을 주입한다. 설정돼 있으면 `SecItemCopyMatching` 을 부르지 않는다.
    /// tearDown 에서 반드시 nil 로 되돌린다 — 남으면 다른 테스트가 실제 키체인을 못 본다.
    nonisolated(unsafe) static var copyMatchingForTesting: (([String: Any], inout CFTypeRef?) -> OSStatus)?

    static func resetQueryCountForTesting() { queryCount = 0 }

    static func copyMatching(_ query: [String: Any], _ result: inout CFTypeRef?) -> OSStatus {
        queryCount += 1
        if let copyMatchingForTesting {
            return copyMatchingForTesting(query, &result)
        }
        return SecItemCopyMatching(query as CFDictionary, &result)
    }
}

/// 기본(login) 키체인이 잠겨 있는지를 **프롬프트 없이** 조회한다.
///
/// 자동 경로가 무프롬프트로 키체인을 읽어도 되는지 판단하는 선행 조건이다. 잠긴 키체인에 대고
/// `SecItemCopyMatching` 을 부르면 no-UI 쿼리여도 '암호 입력' 다이얼로그가 뜨고 블록된다(#210 실측).
/// `SecKeychainGetStatus` 는 상태 비트만 돌려주므로 그 자체로는 다이얼로그를 띄우지 않는다.
///
/// `SecKeychain*` 은 10.10 에서 deprecated 지만 잠금 상태를 묻는 현행 대체 API 가 없다. 경고 1건을
/// 감수한다 — 동적 심볼 조회로 감추면 실패 시 상태를 오판하는 쪽이 더 위험하다.
enum KeychainLockState {
    /// 테스트 주입. 설정돼 있으면 `SecKeychainGetStatus` 를 부르지 않는다.
    /// tearDown 에서 반드시 nil 로 되돌린다. (실제 login 키체인을 잠가서 테스트하지 말 것 —
    /// 사용자 세션 전체가 재인증을 요구받는다.)
    nonisolated(unsafe) static var isUnlockedForTesting: (() -> Bool)?

    /// 잠겨 있지 않고 읽을 수 있는가. 상태 조회 자체가 실패하면 **잠긴 것으로 간주**한다 —
    /// 모르는 상태에서 읽으러 가면 팝업이 뜨는 쪽이 비용이 크다.
    /// `KeychainReader.queryCount` 는 올리지 않는다. 이건 항목 조회가 아니라 상태 조회다.
    static func isDefaultKeychainUnlocked() -> Bool {
        if let isUnlockedForTesting { return isUnlockedForTesting() }
        // nil = **기본 키체인**(보통 login.keychain-db). Claude Code 자격증명이 들어 있는 곳이다.
        var status: SecKeychainStatus = 0
        guard SecKeychainGetStatus(nil, &status) == errSecSuccess else { return false }
        let unlocked = status & SecKeychainStatus(kSecUnlockStateStatus) != 0
        let readable = status & SecKeychainStatus(kSecReadPermStatus) != 0
        return unlocked && readable
    }
}

enum KeychainNoUIQuery {
    private static let uiFailPolicy = resolveUIFailPolicy()

    static func apply(to query: inout [String: Any]) {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context

        // Some legacy Keychain ACL states can still prompt unless the old UI-fail
        // policy is present. Resolve it dynamically to avoid deprecated API usage.
        query[kSecUseAuthenticationUI as String] = uiFailPolicy as CFString
    }

    static func uiFailPolicyForTesting() -> String {
        uiFailPolicy
    }

    private static func resolveUIFailPolicy() -> String {
        let securityPath = "/System/Library/Frameworks/Security.framework/Security"
        guard let handle = dlopen(securityPath, RTLD_NOW) else {
            return "u_AuthUIF"
        }
        defer { dlclose(handle) }

        guard let symbol = dlsym(handle, "kSecUseAuthenticationUIFail") else {
            return "u_AuthUIF"
        }
        let valuePointer = symbol.assumingMemoryBound(to: CFString?.self)
        return (valuePointer.pointee as String?) ?? "u_AuthUIF"
    }
}
#endif

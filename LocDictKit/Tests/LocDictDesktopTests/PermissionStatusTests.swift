import AVFoundation
import IOKit.hid
import Testing
@testable import LocDictDesktop

/// Fixed answers. The tests never touch the real permissions.
private struct FixedAnswers: PermissionReader {
    var microphoneAnswer = AVAuthorizationStatus.authorized
    var anyApp = true
    var allApps: Bool? = true
    var canListen = true
    var access = kIOHIDAccessTypeGranted

    func microphone() -> AVAuthorizationStatus { microphoneAnswer }
    func isTrustedForAnyApp() -> Bool { anyApp }
    func isTrustedForAllApps() -> Bool? { allApps }
    func canListenToEvents() -> Bool { canListen }
    func listenAccess() -> IOHIDAccessType { access }
}

@Suite struct PermissionStatusTests {
    @Test(arguments: [
        (AVAuthorizationStatus.authorized, PermissionState.granted),
        (.denied, .denied),
        (.restricted, .denied),
        (.notDetermined, .notAsked),
    ])
    func microphone(answer: AVAuthorizationStatus, expected: PermissionState) {
        let status = PermissionStatus(reading: FixedAnswers(microphoneAnswer: answer))
        #expect(status.microphone == expected)
        #expect(status[.microphone] == expected)
    }

    @Test(arguments: [
        (true, true, PermissionState.granted),
        // Up to macOS 27.2 there is no permission for single apps.
        (true, nil, .granted),
        (true, false, .grantedForSomeApps),
        (false, false, .notGranted),
        (false, nil, .notGranted),
    ] as [(Bool, Bool?, PermissionState)])
    func insertion(anyApp: Bool, allApps: Bool?, expected: PermissionState) {
        let status = PermissionStatus(reading: FixedAnswers(anyApp: anyApp, allApps: allApps))
        #expect(status.insertion == expected)
        #expect(status[.insertion] == expected)
    }

    @Test(arguments: [
        (true, 0, PermissionState.granted),
        (true, 1, .granted),
        (false, 0, .notGranted),
        (false, 1, .denied),
        (false, 2, .notAsked),
    ])
    func inputMonitoring(canListen: Bool, access: UInt32, expected: PermissionState) {
        let status = PermissionStatus(
            reading: FixedAnswers(canListen: canListen, access: IOHIDAccessType(rawValue: access)))
        #expect(status.inputMonitoring == expected)
        #expect(status[.inputMonitoring] == expected)
    }

    @MainActor @Test func everyPermissionHasItsOwnPlaceInSystemSettings() {
        let addresses = Permission.allCases.map { PermissionRequest.settingsAddress(for: $0).absoluteString }
        #expect(Set(addresses).count == Permission.allCases.count)
        #expect(addresses.allSatisfy { $0.hasPrefix("x-apple.systempreferences:com.apple.preference.security?Privacy_") })
    }
}

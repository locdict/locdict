import AppKit
import ApplicationServices
import AVFoundation
import IOKit.hid

/// What the user has to allow in System Settings.
public enum Permission: Sendable, CaseIterable {
    /// Recording.
    case microphone
    /// Typing into other apps and reading the text around the cursor. Listed under "Accessibility",
    /// since macOS 27.3 under "System & App Protection Override".
    case insertion
    /// Watching keys while another app is in front.
    case inputMonitoring
}

public enum PermissionState: Sendable, Equatable {
    case granted
    /// Granted for some apps only (possible since macOS 27.3). Whether the app in front is one of
    /// them has to be checked when inserting.
    case grantedForSomeApps
    /// Refused by the user or by a rule of the organization that manages this Mac.
    case denied
    /// The user has not been asked yet.
    case notAsked
    /// Not granted. The system does not tell whether the user was ever asked.
    case notGranted
}

/// The permissions as they are right now. Read again whenever it matters: the user can change them
/// at any time.
///
/// Reading never shows a dialog.
public struct PermissionStatus: Sendable, Equatable {
    public var microphone: PermissionState
    public var insertion: PermissionState
    public var inputMonitoring: PermissionState

    public init(microphone: PermissionState, insertion: PermissionState, inputMonitoring: PermissionState) {
        self.microphone = microphone
        self.insertion = insertion
        self.inputMonitoring = inputMonitoring
    }

    public static func current() -> PermissionStatus {
        PermissionStatus(reading: SystemPermissionReader())
    }

    public subscript(permission: Permission) -> PermissionState {
        switch permission {
        case .microphone: microphone
        case .insertion: insertion
        case .inputMonitoring: inputMonitoring
        }
    }

    init(reading reader: some PermissionReader) {
        microphone = switch reader.microphone() {
        case .authorized: .granted
        case .notDetermined: .notAsked
        case .denied, .restricted: .denied
        @unknown default: .denied
        }

        insertion = if !reader.isTrustedForAnyApp() {
            .notGranted
        } else if reader.isTrustedForAllApps() ?? true {
            .granted
        } else {
            .grantedForSomeApps
        }

        inputMonitoring = if reader.canListenToEvents() {
            .granted
        } else {
            switch reader.listenAccess() {
            // The two answers contradict each other. The first one is about the way used here.
            case kIOHIDAccessTypeGranted: .notGranted
            case kIOHIDAccessTypeDenied: .denied
            default: .notAsked
            }
        }
    }
}

// MARK: - Reading

/// The system's answers, untouched. Implementations must not cause a dialog.
protocol PermissionReader {
    func microphone() -> AVAuthorizationStatus
    /// Since macOS 27.3 this is already true if a single app is allowed.
    func isTrustedForAnyApp() -> Bool
    /// `nil` on systems that only know "all apps or none".
    func isTrustedForAllApps() -> Bool?
    func canListenToEvents() -> Bool
    func listenAccess() -> IOHIDAccessType
}

struct SystemPermissionReader: PermissionReader {
    func microphone() -> AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    func isTrustedForAnyApp() -> Bool { AXIsProcessTrusted() }

    func isTrustedForAllApps() -> Bool? {
        guard let query = Self.allAppsQuery else { return nil }
        // Without the prompt option this only reads.
        return AXIsProcessTrustedWithOptions([query.key: query.value] as CFDictionary)
    }

    func canListenToEvents() -> Bool { CGPreflightListenEventAccess() }

    func listenAccess() -> IOHIDAccessType { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) }

    /// `kAXTrustedCheckOptionTargetBundleIdentifier` and `kAXTrustedCheckTargetAllApplications`.
    /// Looked up at run time because only the macOS 27.3 SDK declares them.
    static let allAppsQuery: (key: String, value: String)? = {
        func constant(_ name: String) -> String? {
            let anyLibrary = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
            guard let address = dlsym(anyLibrary, name) else { return nil }
            return address.assumingMemoryBound(to: CFString?.self).pointee as String?
        }
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let value = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
        return (key, value)
    }()
}

// MARK: - Asking

/// Asks the user for permissions. Everything here can show a system dialog or open System Settings,
/// so it is called only when the user presses a button in the setup or in the settings. Never call
/// it at launch, from a dictation or from a test.
@MainActor
public enum PermissionRequest {
    /// Shows the system's question the first time. Later it returns the user's earlier answer.
    public static func askForMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Up to macOS 27.2 this shows the system's question. Since 27.3 there may be no dialog; the app
    /// is then only added to the list in System Settings, so open those as well.
    public static func askForInsertion() {
        if SystemPermissionReader.allAppsQuery != nil {
            _ = CGRequestPostEventAccess()
        } else {
            // The value of `kAXTrustedCheckOptionPrompt`, a global variable Swift 6 does not accept.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }

    public static func askForInputMonitoring() {
        _ = CGRequestListenEventAccess()
    }

    /// Opens System Settings at the list for this permission.
    @discardableResult
    public static func openSystemSettings(for permission: Permission) -> Bool {
        NSWorkspace.shared.open(settingsAddress(for: permission))
    }

    static func settingsAddress(for permission: Permission) -> URL {
        let section = switch permission {
        case .microphone: "Privacy_Microphone"
        // Unchanged in macOS 27.3, although the section has a new name there.
        case .insertion: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)")!
    }
}

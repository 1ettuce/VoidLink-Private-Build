//
//  WidgetShared.swift
//  Compiled into both the app and the widget extension.
//

import AppIntents
import Foundation
import Security

/// What the widget knows about the one PC this phone uses. Written by the app only.
struct WidgetPCState: Codable, Equatable {
    var scheme = "voidlinkwild"
    var uniqueID = ""
    var probeURLs: [String] = []
    var online = false
    var sessionRunning = false
    var leftAt: Date?
    var changedAt = Date.distantPast

    var connectURL: URL? { URL(string: "\(scheme)://connect") }
}

/// The app and the widget share a keychain access group of the same team, so no App Group is needed.
/// The app writes to its own (default) group; the widget is signed with that group as well.
enum WidgetStore {
    private static let service = "VoidLinkHomeWidget"

    static func loadState() -> WidgetPCState? {
        read("state").flatMap { try? JSONDecoder().decode(WidgetPCState.self, from: $0) }
    }

    @discardableResult
    static func save(_ state: WidgetPCState) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        return write(data, "state")
    }

    static func loadFrame() -> Data? { read("frame") }

    @discardableResult
    static func saveFrame(_ jpeg: Data) -> Bool { write(jpeg, "frame") }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func write(_ data: Data, _ account: String) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // Widgets also refresh while the phone is locked.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query(account).merging(attributes) { _, new in new }
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}

/// Control Center button. The system opens the app and runs this in the app's process.
@available(iOS 18.0, *)
struct ConnectPCIntent: AppIntent {
    static let title: LocalizedStringResource = "PC 연결"
    static let openAppWhenRun = true
    static let isDiscoverable = false

    @MainActor func perform() async throws -> some IntentResult {
#if !VOIDLINK_WIDGET
        HomeWidgetBridge.requestConnect()
#endif
        return .result()
    }
}

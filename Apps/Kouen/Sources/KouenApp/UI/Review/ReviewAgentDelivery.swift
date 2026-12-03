import Foundation
import KouenCore
import KouenIPC

/// Shared terminal paste delivery used by Review Changes and PR feedback routing.
enum ReviewAgentDelivery {
    static func sanitize(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        })
    }

    @MainActor
    static func send(_ text: String, to surfaceID: UUID) async -> Bool {
        let clean = sanitize(text)
        let response = await SessionCoordinator.shared.requestDaemon(.sendData(
            surfaceID: surfaceID.uuidString,
            data: AgentHandoffBuilder.bracketedPasteData(for: clean),
            origin: .human
        ))
        if case .ok? = response { return true }
        return false
    }
}

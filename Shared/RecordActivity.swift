// Partagé entre l'appli et l'extension de l'écran verrouillé.
import ActivityKit
import AppIntents
import Foundation

struct RecordAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var recording: Bool
        var start: Date
    }
}

extension Notification.Name {
    static let startRecord = Notification.Name("sjcam.startRecord")
    static let stopRecord = Notification.Name("sjcam.stopRecord")
}

/// Bouton « Arrêter » : s'exécute dans l'appli (qui tourne en arrière-plan pendant l'enregistrement).
struct StopRecordIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Arrêter l'enregistrement"
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .stopRecord, object: nil)
        return .result()
    }
}

/// Bouton « Lancer » : ouvre l'appli, car iOS refuse souvent de démarrer le micro en arrière-plan.
struct StartRecordIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Lancer l'enregistrement"
    static var openAppWhenRun: Bool = true
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .startRecord, object: nil)
        return .result()
    }
}

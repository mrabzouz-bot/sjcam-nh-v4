// Écran verrouillé et Dynamic Island : état, durée, boutons Lancer / Arrêter.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct SJCAMWidgets: WidgetBundle {
    var body: some Widget { RecordLiveActivity() }
}

struct RecordLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordAttributes.self) { ctx in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ctx.state.recording ? "Enregistrement en cours" : "SJCAM by NH : prêt").font(.subheadline)
                    if ctx.state.recording {
                        Text(ctx.state.start, style: .timer).font(.title.monospacedDigit().bold())
                    }
                }
                Spacer()
                ActionButton(recording: ctx.state.recording)
            }
            .padding()
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text(ctx.state.recording ? "REC" : "Prêt").font(.headline).foregroundStyle(.red)
                }
                DynamicIslandExpandedRegion(.center) {
                    if ctx.state.recording { Text(ctx.state.start, style: .timer).font(.title2.monospacedDigit()) }
                }
                DynamicIslandExpandedRegion(.trailing) { ActionButton(recording: ctx.state.recording) }
            } compactLeading: {
                Image(systemName: ctx.state.recording ? "record.circle.fill" : "camera.fill").foregroundStyle(.red)
            } compactTrailing: {
                if ctx.state.recording { Text(ctx.state.start, style: .timer).monospacedDigit().frame(width: 48) }
            } minimal: {
                Image(systemName: "record.circle").foregroundStyle(.red)
            }
        }
    }
}

struct ActionButton: View {
    let recording: Bool
    var body: some View {
        if recording {
            Button(intent: StopRecordIntent()) { Label("Arrêter", systemImage: "stop.fill") }.tint(.red)
        } else {
            Button(intent: StartRecordIntent()) { Label("Lancer", systemImage: "record.circle") }.tint(.red)
        }
    }
}

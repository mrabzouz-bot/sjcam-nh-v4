// App.swift : interface « SJCAM by NH » (accueil, caméra, album). Utilise Engine.swift.
import SwiftUI
import AVFoundation
import Photos
import ActivityKit
import AVKit

let sjRed = Color(red: 0.86, green: 0.10, blue: 0.10)
let sjBlue = Color(red: 0.22, green: 0.60, blue: 1.0)

struct Clip: Identifiable, Hashable {
    let path: String
    var size = 0
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var start: Date? { fileDate(name) }
    var sizeText: String { String(format: "%.2f MB", Double(size) / 1_048_576) }
}

/// Date de début lue dans un nom de fichier (14 premiers chiffres : AAAAMMJJHHMMSS).
func fileDate(_ name: String) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMddHHmmss"
    return f.date(from: String(name.filter(\.isNumber).prefix(14)))
}

extension Camera {
    /// Liste (avec tailles) lue dans la réponse de cmd=3015 ; sinon liste simple.
    func clips() async throws -> [Clip] {
        if let d = try? await call("/?custom=1&cmd=3015"), let t = String(data: d, encoding: .utf8) {
            let rx = try NSRegularExpression(pattern: #"[A-Za-z]:\\([\w\-.\\]+\.(?:MP4|MOV))[^0-9]{0,40}(\d{5,})"#, options: .caseInsensitive)
            let found: [Clip] = rx.matches(in: t, range: NSRange(t.startIndex..., in: t)).compactMap { m in
                guard let a = Range(m.range(at: 1), in: t), let b = Range(m.range(at: 2), in: t) else { return nil }
                return Clip(path: "/" + t[a].replacingOccurrences(of: "\\", with: "/"), size: Int(t[b]) ?? 0)
            }
            if !found.isEmpty { return found }
        }
        return try await listVideos().map { Clip(path: $0) }
    }
}

func saveToPhotos(_ url: URL, date: Date?) async throws {
    let st = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard st == .authorized || st == .limited else {
        throw NSError(domain: "SJCAM", code: 5, userInfo: [NSLocalizedDescriptionKey: "Accès à Photos refusé (Réglages > SJCAM by NH)"])
    }
    try await PHPhotoLibrary.shared().performChanges {
        let req = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        if let date { req?.creationDate = date }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var host = UserDefaults.standard.string(forKey: "host") ?? "192.168.1.254" {
        didSet { UserDefaults.standard.set(host, forKey: "host") }
    }
    @Published var connected = false
    @Published var entered = false {
        didSet {
            if entered { beginSession(); startWatching(); syncActivity() }
            else { endSession(); stopWatching(); endActivity() }
        }
    }
    @Published var recording = false {
        didSet { if activity != nil { syncActivity() } }
    }
    @Published var startedAt = Date()
    @Published var status = ""
    @Published var clips: [Clip] = []
    @Published var selected = Set<String>()
    @Published var busy = false
    @Published var camState = ""
    @Published var armed = false
    @Published var log: [String] = []
    @Published var continuous = UserDefaults.standard.bool(forKey: "continuous") {
        didSet { UserDefaults.standard.set(continuous, forKey: "continuous") }
    }
    @Published var shiftMs = UserDefaults.standard.integer(forKey: "shiftMs") {
        didSet { UserDefaults.standard.set(shiftMs, forKey: "shiftMs") }
    }
    @Published var playing: Clip?
    @Published var confirmDelete = false
    @Published var inputs: [AVAudioSessionPortDescription] = []
    let recorder = Recorder()
    let keepAlive = KeepAlive()
    var cam: Camera { Camera(host: host) }
    static let shared = Model()
    private var activity: Activity<RecordAttributes>?

    init() {
        purgeOldSounds()
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
            Task { @MainActor in
                guard let m = self, m.entered, !m.recorder.isRecording else { return }
                if m.continuous { m.armMic() } else { m.keepAlive.start() }   // relance après un appel, Siri, etc.
            }
        }
        NotificationCenter.default.addObserver(forName: .startRecord, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if let m = self, !m.recording { await m.toggleRecord() } }
        }
        NotificationCenter.default.addObserver(forName: .stopRecord, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if let m = self, m.recording { await m.toggleRecord() } }
        }
    }

    /// Journal visible dans l'écran Caméra : sert à comprendre ce qui s'est passé écran verrouillé.
    func note(_ text: String) {
        let bg = UIApplication.shared.applicationState == .background ? "arrière-plan" : "avant-plan"
        log.insert("\(Date().formatted(date: .omitted, time: .standard)) [\(bg)] \(text)", at: 0)
        if log.count > 40 { log.removeLast() }
    }

    func beginSession() {
        if continuous { armMic() }
        else {
            let ok = keepAlive.start()
            note("Veille \(ok ? "active" : "ÉCHEC")")
            status = ok ? "En veille : le son démarre avec la caméra, même écran verrouillé." : "La veille n'a pas pu démarrer."
        }
    }
    func endSession() { disarmMic(); keepAlive.stop() }

    /// Démarre le micro (appelé quand la caméra est lancée avec son bouton, éventuellement écran verrouillé).
    func startMicNow() {
        do {
            let u = try recorder.start()
            note("Micro démarré : \(u.lastPathComponent)")
            status = "Caméra lancée avec son bouton : son enregistré."
        } catch {
            note("ÉCHEC micro : \(error.localizedDescription)")
            status = "Caméra lancée, mais iOS a refusé le micro en arrière-plan : essaie le mode continu."
        }
    }

    // Micro « armé » : enregistré en continu pendant que l'écran Caméra est ouvert, même écran verrouillé.
    func armMic() {
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            Task { @MainActor in
                guard ok, self.entered else { return }
                do {
                    try self.recorder.start()
                    self.armed = true
                    self.status = "Micro armé : le son est enregistré en continu, même écran verrouillé."
                } catch { self.armed = false; self.status = "Micro impossible : \(error.localizedDescription)" }
            }
        }
    }
    func disarmMic() { recorder.stop(); armed = false }

    /// Supprime les enregistrements de plus de 48 h.
    func purgeOldSounds() {
        let files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        for u in files where u.lastPathComponent.hasPrefix("son_") && u.pathExtension == "m4a" {
            if let d = fileDate(u.lastPathComponent), Date().timeIntervalSince(d) > 48 * 3600 { try? FileManager.default.removeItem(at: u) }
        }
    }

    // Écran verrouillé / Dynamic Island
    func syncActivity() {
        let content = ActivityContent(state: RecordAttributes.ContentState(recording: recording, start: startedAt), staleDate: nil)
        if let a = activity {
            Task { await a.update(content) }
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            activity = try? Activity.request(attributes: RecordAttributes(), content: content)
        }
    }
    func endActivity() {
        let a = activity
        activity = nil
        Task { await a?.end(nil, dismissalPolicy: .immediate) }
    }

    func run(_ work: () async throws -> String) async {
        busy = true
        defer { busy = false }
        do { status = try await work() } catch { status = "Erreur : \(error.localizedDescription)" }
    }

    func connect() async {
        do { try await cam.call("/?custom=1&cmd=3014"); connected = true } catch { connected = false }
    }

    // Micro
    func loadInputs() {
        AVAudioSession.sharedInstance().requestRecordPermission { _ in }
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .mixWithOthers])
        try? s.setActive(true)
        inputs = s.availableInputs ?? []
    }
    var currentInput: String { AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "Micro iPhone" }
    func pick(_ p: AVAudioSessionPortDescription) {
        try? AVAudioSession.sharedInstance().setPreferredInput(p)
        objectWillChange.send()
    }

    // Détection du bouton physique : cmd=2016 donne la durée d'enregistrement en cours (0 = arrêtée).
    private var watching: Task<Void, Never>?
    func startWatching() {
        watching?.cancel()
        watching = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await self?.poll()
            }
        }
    }
    func stopWatching() { watching?.cancel() }
    func poll() async {
        guard entered, !busy else { return }
        guard let d = try? await cam.call("/?custom=1&cmd=2016"), let t = String(data: d, encoding: .utf8) else {
            camState = "Surveillance : caméra injoignable"; return
        }
        // Réponse : « 2016 <statut> <secondes> » (balises XML ignorées)
        let nums = t.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
        guard nums.count >= 3, nums[0] == 2016, nums[1] == 0 else {
            camState = "Surveillance : réponse inattendue « \(t.prefix(60)) »"; return
        }
        let secs = nums[2]
        camState = "Dernière lecture \(Date().formatted(date: .omitted, time: .standard)) · durée \(secs) s · micro \(recorder.isRecording ? "actif" : "éteint") · veille \(keepAlive.active ? "oui" : "non")"
        if secs > 0 && !recording {
            note("Caméra en enregistrement (durée \(secs) s)")
            if !recorder.isRecording { startMicNow() }
            startedAt = Date().addingTimeInterval(-Double(secs)); recording = true
        } else if secs == 0 && recording && Date().timeIntervalSince(startedAt) > 5 {
            note("Caméra arrêtée")
            recording = false
            if !continuous { recorder.stop() }
            status = "Caméra arrêtée : va dans Album pour récupérer la vidéo."
        } else if continuous, !recording, let t = recorder.startedAt, Date().timeIntervalSince(t) > 3 * 3600 {
            recorder.rotate()   // nouveau fichier son toutes les 3 h (hors enregistrement)
        }
    }

    // Enregistrement : le micro est déjà armé, on lance (ou arrête) seulement la caméra.
    func toggleRecord() async {
        if recording {
            await run {
                defer { recording = false; if !continuous { recorder.stop() } }
                try await cam.call("/?custom=1&cmd=2001&par=0")
                return continuous ? "Caméra arrêtée. Le micro reste armé. Va dans Album pour récupérer la vidéo." : "Caméra et son arrêtés. Va dans Album pour récupérer la vidéo."
            }
        } else {
            await run {
                let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    AVAudioSession.sharedInstance().requestRecordPermission { c.resume(returning: $0) }
                }
                guard ok else { return "Micro refusé : autorise-le dans Réglages." }
                let wasArmed = recorder.isRecording
                let url = try recorder.start()
                if !wasArmed { try await Task.sleep(nanoseconds: 1_500_000_000) }   // le son démarre avant la caméra
                do { try await cam.call("/?custom=1&cmd=2001&par=1") } catch { if !wasArmed { recorder.stop() }; throw error }
                startedAt = Date(); recording = true
                return "Caméra lancée. Son : \(url.lastPathComponent). Tape dans tes mains au début."
            }
        }
    }

    // Album
    func refresh() async {
        await run {
            clips = try await cam.clips().sorted { $0.name > $1.name }
            return clips.isEmpty ? "Aucune vidéo (carte SD ?)." : "\(clips.count) vidéo(s). Touche pour sélectionner, puis télécharge."
        }
    }

    func playURL(_ c: Clip) -> URL? { URL(string: "http://\(host)\(c.path)") }

    /// Supprime des vidéos de la carte SD de la caméra (cmd=4003), puis vérifie qu'elles ont disparu.
    func delete(_ list: [Clip]) async {
        await run {
            var done = 0
            for c in list {
                status = "Suppression de \(c.name)…"
                if await deleteOne(c) { done += 1 }
            }
            selected.removeAll()
            clips = ((try? await cam.clips()) ?? clips).sorted { $0.name > $1.name }
            return done == list.count ? "\(done) vidéo(s) supprimée(s) de la caméra."
                                      : "\(done)/\(list.count) supprimée(s) : la caméra a refusé la commande pour les autres."
        }
    }
    private func deleteOne(_ c: Clip) async -> Bool {
        let n = c.name
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~:/"))
        for path in ["A:\\DCIM\\MOVIE\\\(n)", "A:/DCIM/MOVIE/\(n)", c.path] {
            let q = path.addingPercentEncoding(withAllowedCharacters: ok) ?? path
            guard let d = try? await cam.call("/?custom=1&cmd=4003&str=\(q)"), let t = String(data: d, encoding: .utf8) else { continue }
            let nums = t.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
            guard nums.count >= 2, nums[0] == 4003, nums[1] == 0 else { continue }
            let left = (try? await cam.clips()) ?? []
            if !left.contains(where: { $0.name == n }) { return true }
        }
        return false
    }

    func thumb(_ c: Clip) -> URL? { URL(string: "http://\(host)\(c.path.uppercased())?custom=1&cmd=4001") }

    func pairedAudio(for videoName: String) -> (url: URL, expected: Double)? {
        guard let vd = fileDate(videoName) else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        let cands = files.compactMap { u -> (url: URL, expected: Double)? in
            guard u.lastPathComponent.hasPrefix("son_"), u.pathExtension == "m4a",
                  let ad = fileDate(u.lastPathComponent) else { return nil }
            return (url: u, expected: vd.timeIntervalSince(ad))
        }.filter { $0.expected > -10 && $0.expected < 43200 }
        return cands.filter { $0.expected >= 0 }.min { $0.expected < $1.expected } ?? cands.min { $0.expected < $1.expected }
    }

    /// Télécharge, synchronise, enregistre dans Photos, puis supprime les fichiers temporaires.
    func process(_ c: Clip) async throws -> String {
        status = "Téléchargement de \(c.name)…"
        let video = try await cam.download(c.path)
        var final = video, trusted = true, note = "Vidéo enregistrée dans Photos (aucun son associé, son d'origine gardé)."
        if let pair = pairedAudio(for: c.name) {
            status = "Synchronisation…"
            if recorder.current == pair.url { recorder.rotate() }   // ferme le fichier en cours pour pouvoir le lire
            let out = docs.appendingPathComponent(video.deletingPathExtension().lastPathComponent + "_sync.mp4")
            do {
                let (off, conf) = try await Sync.merge(video: video, audio: pair.url, output: out, expected: pair.expected, shift: Double(shiftMs) / 1000)
                final = out
                trusted = conf >= 10 && abs(off - pair.expected) <= 4
                let nb = String(format: "décalage %+.2f s, attendu %+.1f s, confiance %.0f", off, pair.expected, conf)
                note = trusted ? "Vidéo synchronisée enregistrée dans Photos (\(nb))."
                               : "Vidéo enregistrée dans Photos, mais synchro douteuse (\(nb)) : vérifie à l'écoute, originaux gardés."
            } catch {
                trusted = false
                note = "Synchro impossible (\(error.localizedDescription)) : vidéo enregistrée avec le son de la caméra, son iPhone gardé."
            }
        }
        try await saveToPhotos(final, date: c.start)
        var trash = [final]
        if trusted { trash.append(video) }   // le son continu est gardé (autres vidéos), purgé après 48 h
        trash.forEach { try? FileManager.default.removeItem(at: $0) }
        return note
    }

    func downloadSelected() async {
        let todo = clips.filter { selected.contains($0.id) }
        await run {
            var notes: [String] = []
            for c in todo { notes.append(try await process(c)) }
            selected.removeAll()
            return notes.joined(separator: "\n")
        }
    }
}

@main
struct SJCAMbyNHApp: App {
    @StateObject private var model = Model.shared
    init() { _ = Model.shared }
    var body: some Scene {
        WindowGroup {
            TabView {
                CameraTab().tabItem { Label("Caméra", systemImage: "camera.fill") }
                AlbumTab().tabItem { Label("Album", systemImage: "photo.on.rectangle") }
            }
            .tint(sjRed)
            .preferredColorScheme(.light)
            .environmentObject(model)
        }
    }
}

// MARK: - Dessin de la caméra (accueil)
struct CameraArt: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 34)
                .fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.08)], startPoint: .top, endPoint: .bottom))
            VStack(spacing: 16) {
                ZStack {
                    Circle().fill(Color(white: 0.06)).frame(width: 100, height: 100)
                    Circle().stroke(Color(white: 0.32), lineWidth: 6).frame(width: 100, height: 100)
                    Circle().fill(LinearGradient(colors: [sjBlue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 54, height: 54)
                    Circle().fill(.white.opacity(0.85)).frame(width: 12, height: 12).offset(x: -9, y: -9)
                }
                RoundedRectangle(cornerRadius: 10)
                    .fill(LinearGradient(colors: [Color(white: 0.78), Color(white: 0.42)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 132, height: 124)
                    .overlay(Text("C300").font(.footnote.bold()).foregroundStyle(.white).padding(.bottom, 8), alignment: .bottom)
                Circle().stroke(.white, lineWidth: 3).frame(width: 34, height: 34)
            }
            .padding(.vertical, 22)
        }
        .frame(width: 164, height: 310)
        .shadow(color: .black.opacity(0.25), radius: 14, y: 8)
    }
}


// MARK: - Onglet Caméra
struct CameraTab: View {
    @EnvironmentObject var m: Model
    var body: some View {
        Group { if m.entered { RecordView() } else { ConnectView() } }
            .task { m.loadInputs(); await m.connect() }
    }
}

struct ConnectView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("SJCAM by NH").font(.subheadline).foregroundStyle(.secondary)
                Text(m.connected ? "Caméra connectée" : "Caméra non connectée").font(.title.bold())
                Text("C300").font(.headline).foregroundStyle(.secondary)
                Image("camera").resizable().scaledToFit().frame(height: 300).padding(.vertical, 8)
                if m.connected {
                    Button { m.entered = true } label: {
                        Text("Entrer").font(.title3.bold()).frame(maxWidth: .infinity).padding()
                            .background(sjBlue).foregroundStyle(.white).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                } else {
                    Text("Connecte l'iPhone au Wi-Fi de la caméra (réseau C300_…), puis réessaie.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    TextField("Adresse de la caméra", text: $m.host).textFieldStyle(.roundedBorder)
                        .keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                    Button("Réessayer") { Task { await m.connect() } }.buttonStyle(.borderedProminent).tint(sjBlue)
                }
                Stepper(value: $m.shiftMs, in: -3000...3000, step: 50) {
                    Text("Correction du son : \(m.shiftMs) ms").font(.footnote)
                }
                Text("Positif : le son passe plus tôt. Négatif : plus tard.").font(.caption2).foregroundStyle(.secondary)
                Toggle("Mode continu (micro toujours armé)", isOn: $m.continuous).font(.footnote)
                Text("Désactivé : le son démarre avec la caméra, même écran verrouillé, si iOS l'autorise. Activé : le micro enregistre en continu tant que l'écran Caméra est ouvert (plus sûr, mais batterie et vie privée).").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }
}

struct RecordView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button { m.entered = false } label: { Image(systemName: "arrow.left").font(.title2) }.disabled(m.recording)
                Spacer()
                Menu {
                    ForEach(m.inputs, id: \.uid) { p in Button(p.portName) { m.pick(p) } }
                } label: { Label(m.currentInput, systemImage: "mic.fill") }
            }
            .padding(.horizontal)
            Spacer()
            Image(systemName: m.recording ? "waveform.circle.fill" : (m.armed ? "mic.circle.fill" : "mic.slash.circle"))
                .font(.system(size: 96)).foregroundStyle(m.recording ? sjRed : (m.armed ? .green : .gray))
            Text(m.recording ? "Caméra en cours · son enregistré" : (m.armed ? "Micro armé (mode continu)" : "En veille : le son démarre avec la caméra")).font(.title3.bold())
            TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                let s = m.recording ? Int(ctx.date.timeIntervalSince(m.startedAt)) : 0
                VStack(spacing: 12) {
                    Text(String(format: "%02d:%02d", s / 60, s % 60)).font(.system(size: 40, weight: .medium).monospacedDigit())
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color(white: 0.9))
                            Capsule().fill(sjBlue).frame(width: g.size.width * m.recorder.level())
                        }
                    }
                    .frame(height: 10).padding(.horizontal, 40)
                }
            }
            Spacer()
            Button { Task { await m.toggleRecord() } } label: {
                ZStack {
                    Circle().stroke(.primary, lineWidth: 4).frame(width: 84, height: 84)
                    if m.recording { RoundedRectangle(cornerRadius: 6).fill(sjRed).frame(width: 34, height: 34) }
                    else { Circle().fill(.primary).frame(width: 66, height: 66) }
                }
            }
            .disabled(m.busy)
            Text(m.status).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
            Text(m.camState).font(.caption2).foregroundStyle(.secondary).padding(.horizontal)
            DisclosureGroup("Journal") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(m.log.enumerated()), id: \.offset) { Text($0.element).font(.caption2.monospaced()) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 150)
            }
            .font(.footnote).padding(.horizontal)
            Spacer(minLength: 8)
        }
    }
}

// MARK: - Onglet Album (grille de miniatures)
struct AlbumTab: View {
    @EnvironmentObject var m: Model
    let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
    var body: some View {
        NavigationStack {
            ScrollView {
                if m.clips.isEmpty {
                    Text(m.busy ? "Chargement…" : "Aucune vidéo trouvée. Tire vers le bas pour actualiser.").foregroundStyle(.secondary).padding(.top, 80)
                }
                LazyVGrid(columns: cols, spacing: 2) { ForEach(m.clips) { Tile(clip: $0) } }
                Text(m.status).font(.footnote).foregroundStyle(.secondary).padding()
            }
            .refreshable { await m.refresh() }
            .task(id: m.connected) { if m.connected { await m.refresh() } }
            .navigationTitle("Album")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .destructive) { m.confirmDelete = true } label: { Image(systemName: "trash") }
                        .disabled(m.selected.isEmpty || m.busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await m.downloadSelected() } } label: { Image(systemName: "arrow.down.to.line") }
                        .disabled(m.selected.isEmpty || m.busy)
                }
            }
            .confirmationDialog("Supprimer \(m.selected.count) vidéo(s) de la caméra ? Action définitive.",
                                isPresented: $m.confirmDelete, titleVisibility: .visible) {
                Button("Supprimer", role: .destructive) {
                    Task { await m.delete(m.clips.filter { m.selected.contains($0.id) }) }
                }
            }
            .fullScreenCover(item: $m.playing) { PlayerScreen(clip: $0).environmentObject(m) }
        }
    }
}

struct Tile: View {
    @EnvironmentObject var m: Model
    let clip: Clip
    var body: some View {
        let on = m.selected.contains(clip.id)
        Color(white: 0.9)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                AsyncImage(url: m.thumb(clip)) { phase in
                    if let img = phase.image { img.resizable().scaledToFill() }
                    else { Image(systemName: "video.fill").foregroundStyle(.gray) }
                }
            }
            .clipped()
            .overlay { if on { sjBlue.opacity(0.28) } }
            .overlay(alignment: .bottomLeading) {
                Label(clip.sizeText, systemImage: "play.circle").font(.caption.bold())
                    .foregroundStyle(.white).shadow(radius: 2).padding(6)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? sjBlue : .white).shadow(radius: 2).padding(10)
                    .contentShape(Rectangle())
                    .onTapGesture { if on { m.selected.remove(clip.id) } else { m.selected.insert(clip.id) } }
            }
            .contentShape(Rectangle())
            .onTapGesture { m.playing = clip }
    }
}

// MARK: - Lecture d'une vidéo de la caméra (avant téléchargement)
struct PlayerScreen: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) private var dismiss
    let clip: Clip
    @State private var player: AVPlayer?
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(clip.start?.formatted(date: .abbreviated, time: .shortened) ?? clip.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Fermer") { dismiss() } }
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { dismiss(); m.selected = [clip.id]; Task { await m.downloadSelected() } } label: {
                            Label("Télécharger", systemImage: "arrow.down.circle")
                        }
                        Spacer()
                        Button(role: .destructive) { confirm = true } label: { Label("Supprimer", systemImage: "trash") }
                    }
                }
                .confirmationDialog("Supprimer cette vidéo de la caméra ? Action définitive.", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Supprimer", role: .destructive) { dismiss(); Task { await m.delete([clip]) } }
                }
        }
        .onAppear {
            if !m.recording {   // pendant un enregistrement on ne touche pas à la session audio
                try? AVAudioSession.sharedInstance().setCategory(.playback)
                try? AVAudioSession.sharedInstance().setActive(true)
            }
            if let u = m.playURL(clip) { player = AVPlayer(url: u); player?.play() }
        }
        .onDisappear {
            player?.pause(); player = nil
            if !m.recording { m.loadInputs() }
        }
    }
}

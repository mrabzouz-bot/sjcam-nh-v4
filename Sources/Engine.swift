// Engine.swift : caméra (HTTP), enregistreur audio, synchronisation. Utilisé par App.swift.
// 1) lance la caméra SJCAM en Wi-Fi + enregistre le son de l'iPhone (son_AAAA-MM-JJ_HH-MM-SS.m4a)
// 2) récupère une vidéo de la caméra
// 3) trouve le décalage son/vidéo (corrélation GCC-PHAT) et crée une 3e vidéo avec le bon son.
import SwiftUI
import AVFoundation

let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

func stamp() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return f.string(from: Date())
}

// MARK: - Caméra (API HTTP des SJCAM Novatek, non vérifiée sur la C300)
struct Camera {
    var host: String

    @discardableResult
    func call(_ query: String) async throws -> Data {
        guard let url = URL(string: "http://\(host)\(query)") else { throw URLError(.badURL) }
        var r = URLRequest(url: url)
        r.timeoutInterval = 6
        return try await URLSession.shared.data(for: r).0
    }

    /// Cherche les chemins *.MP4 / *.MOV dans la liste de fichiers (XML ou page HTML).
    func listVideos() async throws -> [String] {
        let rx = try NSRegularExpression(pattern: #"[\w\-./\\:]+\.(?:MP4|MOV)"#, options: .caseInsensitive)
        for q in ["/?custom=1&cmd=3015", "/DCIM/MOVIE/", "/DCIM/"] {
            guard let d = try? await call(q), let t = String(data: d, encoding: .utf8) else { continue }
            let base = q.hasPrefix("/DCIM") ? q : ""
            let found: [String] = rx.matches(in: t, range: NSRange(t.startIndex..., in: t)).compactMap { m in
                guard let r = Range(m.range, in: t) else { return nil }
                var p = t[r].replacingOccurrences(of: "\\", with: "/")
                if let i = p.firstIndex(of: ":") { p = String(p[p.index(after: i)...]) }
                if !p.hasPrefix("/") { p = "/" + p }
                if !p.dropFirst().contains("/") {
                    if base.isEmpty { return nil }          // nom seul, sans dossier : ignoré
                    p = base + String(p.dropFirst())
                }
                return p
            }
            if !found.isEmpty { return Array(Set(found)).sorted() }
        }
        return []
    }

    func download(_ path: String) async throws -> URL {
        guard let url = URL(string: "http://\(host)\(path)") else { throw URLError(.badURL) }
        let (tmp, resp) = try await URLSession.shared.download(from: url)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw NSError(domain: "SJCamSync", code: 6, userInfo: [NSLocalizedDescriptionKey: "La caméra a refusé le téléchargement (code \(code)). Arrête l'aperçu et réessaie."])
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path))?[.size] as? Int ?? 0
        guard size > 100_000 else {
            throw NSError(domain: "SJCamSync", code: 7, userInfo: [NSLocalizedDescriptionKey: "Fichier reçu trop petit (\(size) octets) : la caméra est peut-être occupée."])
        }
        let dest = docs.appendingPathComponent((path as NSString).lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }
}

// MARK: - Enregistreur audio (micro actif de l'iPhone : filaire, USB-C ou Bluetooth)
final class Recorder {
    private var rec: AVAudioRecorder?
    private(set) var current: URL?
    private(set) var startedAt: Date?
    var isRecording: Bool { rec?.isRecording == true }

    @discardableResult
    func start() throws -> URL {
        if let c = current, isRecording { return c }
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .mixWithOthers])
        try s.setActive(true)
        let url = docs.appendingPathComponent("son_\(stamp()).m4a")
        let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 44100,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
        rec = try AVAudioRecorder(url: url, settings: settings)
        rec?.isMeteringEnabled = true
        guard rec?.record() == true else { throw NSError(domain: "SJCamSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Impossible de démarrer le micro"]) }
        current = url; startedAt = Date()
        return url
    }

    /// Ferme le fichier en cours (indispensable avant de le lire : un .m4a n'est lisible qu'une fois terminé).
    func stop() { rec?.stop(); rec = nil; current = nil; startedAt = nil }
    func rotate() { stop(); _ = try? start() }

    /// Niveau sonore 0...1 (pour l'indicateur).
    func level() -> Double {
        guard let r = rec, r.isRecording else { return 0 }
        r.updateMeters()
        return max(0, min(1, Double((r.averagePower(forChannel: 0) + 60) / 60)))
    }
}

// MARK: - Synchronisation
enum Sync {
    static let rate = 8000.0

    /// Son mono 8 kHz des `seconds` premières secondes d'un fichier audio ou vidéo.
    static func pcm(_ url: URL, seconds: Double, start: Double = 0) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw NSError(domain: "SJCamSync", code: 2, userInfo: [NSLocalizedDescriptionKey: "Pas de piste audio dans \(url.lastPathComponent)"])
        }
        let reader = try AVAssetReader(asset: asset)
        if start > 0 {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: seconds, preferredTimescale: 600))
        }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(out)
        reader.startReading()
        var samples = [Float]()
        let wanted = Int(seconds * rate)
        while samples.count < wanted, let buf = out.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buf) {
            let n = CMBlockBufferGetDataLength(block)
            var d = [Int16](repeating: 0, count: n / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: &d)
            samples += d.map { Float($0) / 32768 }
        }
        return samples
    }

    static func fft(_ re: inout [Double], _ im: inout [Double], inverse: Bool) {
        let n = re.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var len = 2
        while len <= n {
            let ang = 2 * Double.pi / Double(len) * (inverse ? 1 : -1)
            let wr = cos(ang), wi = sin(ang)
            var i = 0
            while i < n {
                var cr = 1.0, ci = 0.0
                for k in 0..<len / 2 {
                    let a = i + k, b = i + k + len / 2
                    let xr = re[b] * cr - im[b] * ci, xi = re[b] * ci + im[b] * cr
                    re[b] = re[a] - xr; im[b] = im[a] - xi
                    re[a] += xr; im[a] += xi
                    let t = cr * wr - ci * wi
                    ci = cr * wi + ci * wr
                    cr = t
                }
                i += len
            }
            len <<= 1
        }
        if inverse { for i in 0..<n { re[i] /= Double(n); im[i] /= Double(n) } }
    }

    /// Décalage en secondes : > 0 = le t=0 de la vidéo correspond à `lag` s dans l'enregistrement du téléphone.
    static func offset(phone p: [Float], video v: [Float]) -> (lag: Double, confidence: Double) {
        var n = 1
        while n < p.count + v.count { n <<= 1 }
        var pR = [Double](repeating: 0, count: n), pI = pR, vR = pR, vI = pR
        for i in 0..<p.count { pR[i] = Double(p[i]) }
        for i in 0..<v.count { vR[i] = Double(v[i]) }
        fft(&pR, &pI, inverse: false)
        fft(&vR, &vI, inverse: false)
        var rR = pR, rI = pI
        for i in 0..<n {
            let a = pR[i] * vR[i] + pI[i] * vI[i]      // P · conj(V)
            let b = pI[i] * vR[i] - pR[i] * vI[i]
            let m = (a * a + b * b).squareRoot() + 1e-12  // PHAT
            rR[i] = a / m; rI[i] = b / m
        }
        fft(&rR, &rI, inverse: true)
        var best = 0, peak = -Double.infinity, sum = 0.0
        for i in 0..<n {
            sum += abs(rR[i])
            if rR[i] > peak { peak = rR[i]; best = i }
        }
        let lag = best > n / 2 ? best - n : best
        return (Double(lag) / rate, peak / (sum / Double(n) + 1e-12))
    }

    /// Crée `output` : image de la caméra + son du téléphone, recalés.
    static func merge(video: URL, audio: URL, output: URL, expected: Double, shift: Double = 0) async throws -> (Double, Double) {
        let v = try await pcm(video, seconds: 30)
        let ws = max(0, expected - 20)   // le son est continu : on n'analyse que la zone autour du début de la vidéo
        let p = try await pcm(audio, seconds: 60, start: ws)
        guard p.count > 16000 else {
            throw NSError(domain: "SJCamSync", code: 8, userInfo: [NSLocalizedDescriptionKey: "Le son enregistré ne couvre pas cette vidéo (micro non armé à ce moment-là ?)"])
        }
        let (rel, conf) = offset(phone: p, video: v)
        let lag = ws + rel
        let off = lag + shift   // shift : correction manuelle en secondes (positif = son plus tôt)

        let va = AVURLAsset(url: video), aa = AVURLAsset(url: audio)
        guard let vTrack = try await va.loadTracks(withMediaType: .video).first,
              let aTrack = try await aa.loadTracks(withMediaType: .audio).first else {
            throw NSError(domain: "SJCamSync", code: 3, userInfo: [NSLocalizedDescriptionKey: "Piste vidéo ou audio introuvable"])
        }
        let vDur = try await va.load(.duration)
        let aDur = try await aa.load(.duration)
        let comp = AVMutableComposition()
        let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try cv.insertTimeRange(CMTimeRange(start: .zero, duration: vDur), of: vTrack, at: .zero)
        cv.preferredTransform = try await vTrack.load(.preferredTransform)

        let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let o = CMTime(seconds: abs(off), preferredTimescale: 600)
        if off >= 0 {   // le téléphone a démarré avant la caméra : on coupe le début du son
            let d = min(vDur, aDur - o)
            try ca.insertTimeRange(CMTimeRange(start: o, duration: d), of: aTrack, at: .zero)
        } else {        // le téléphone a démarré après : on décale le son
            let d = min(vDur - o, aDur)
            try ca.insertTimeRange(CMTimeRange(start: .zero, duration: d), of: aTrack, at: o)
        }

        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            try? FileManager.default.removeItem(at: output)
            guard let ex = AVAssetExportSession(asset: comp, presetName: preset) else { continue }
            ex.outputURL = output
            ex.outputFileType = .mp4
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                ex.exportAsynchronously { c.resume() }
            }
            if ex.status == .completed { return (lag, conf) }
        }
        throw NSError(domain: "SJCamSync", code: 4, userInfo: [NSLocalizedDescriptionKey: "L'export a échoué"])
    }
}

// MARK: - Maintien en arrière-plan (silence en boucle) pour que la surveillance du bouton et l'écran verrouillé continuent
final class KeepAlive {
    private var player: AVAudioPlayer?
    private var observing = false
    var active: Bool { player?.isPlaying == true }

    @discardableResult
    func start() -> Bool {
        guard player == nil else { return active }
        if !observing {   // relance le silence après un appel, Siri, etc.
            observing = true
            NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
                let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self?.player?.play()
                }
            }
        }
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .mixWithOthers])
        try? s.setActive(true)
        player = try? AVAudioPlayer(data: Self.silence())
        player?.numberOfLoops = -1
        return player?.play() ?? false
    }

    func stop() { player?.stop(); player = nil }

    /// Fichier WAV d'une seconde de silence (8 kHz, mono, 16 bits).
    static func silence() -> Data {
        let n = 8000
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + n * 2))
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(n * 2))
        d.append(Data(count: n * 2))
        return d
    }
}

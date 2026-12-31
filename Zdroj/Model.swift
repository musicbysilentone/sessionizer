import AppKit
import ApplicationServices
import AVFoundation
import Combine

enum Faze: Equatable {
    case pripraveno, odpocet, nahrava, uklada
    case hotovo(URL)
}

let zvukAbletonu = "ableton"

@MainActor
final class Model: ObservableObject {
    @Published var faze: Faze = .pripraveno
    @Published var kamery: [Zarizeni] = []
    @Published var kameraID = "" { didSet { if kameraID != oldValue { zapniKameru() } } }
    @Published var okna: [OknoAbletonu] = []
    @Published var oknoID: CGWindowID = 0 { didSet { if oknoID != oldValue { zapniOkno() } } }
    @Published var vstupy: [Zarizeni] = []
    @Published var zdrojZvuku = zvukAbletonu { didSet { if zdrojZvuku != oldValue { zapniZvuk() } } }
    @Published var hlasitost = Hlasitost()
    @Published var zpravaZvuku = "Čekám na zvuk"
    @Published var zvukVPoradku = false
    @Published var fps = 30 { didSet { if fps != oldValue { zmenFPS() } } }
    @Published var kameraUmi60 = false
    @Published var zbyva = 3
    /// Velikost okna Abletonu v bodech.
    @Published private(set) var velikostOkna = CGSize.zero
    @Published var shift = 0.35 { didSet { predejZaber() } }
    @Published var podilKamery = 1.0 / 3.0 { didSet { predejZaber() } }
    @Published var rucniCara: Double? { didSet { predejZaber() } }
    @Published var oznacuje = false { didSet { predejZaber() } }
    @Published var caraNalezena = false
    @Published var spustitPrehravani = false { didSet { if spustitPrehravani { pozadejOvladani() } } }
    @Published var cas = 0
    @Published var chyba: String?
    @Published var maObrazovku = CGPreflightScreenCaptureAccess()
    @Published var maKameru = true

    let motor = Motor()
    let nahled = NahledView()
    var onFaze: ((Faze) -> Void)?

    private var timer: Timer?
    private var meterTimer: Timer?
    private var zacatek = Date()
    private var odpocitavani: Task<Void, Never>?
    private let spicka = Sdilene(Hlasitost())
    private var posledniLevy = Date.distantPast
    private var posledniPravy = Date.distantPast
    private var aktivita: NSObjectProtocol?

    // MARK: Start

    func start() {
        aktivita = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "Nahrávání")

        let defaults = UserDefaults.standard
        if defaults.integer(forKey: "fps") == 60 { fps = 60 }
        if defaults.object(forKey: "podil") != nil {
            podilKamery = min(0.75, max(0.2, defaults.double(forKey: "podil")))
        }
        if defaults.object(forKey: "shift") != nil { shift = defaults.double(forKey: "shift") }
        predejZaber()

        nahled.onDrag = { [weak self] dy in
            guard let self = self, !self.oznacuje, self.jdePosouvat else { return }
            // Kolik posunu odpovídá jednomu bodu tažení v náhledu.
            let shown = Double(self.nahled.bounds.height) * (1 - self.podilKamery)
            let step = self.vyskaZaberu / shown / (Double(self.velikostOkna.height) - self.vyskaZaberu)
            self.shift = min(1, max(0, self.shift - Double(dy) * step))
        }
        nahled.onSplit = { [weak self] share in
            guard let self = self, self.faze == .pripraveno else { return }
            // U třetiny, půlky a dvou třetin se hranice přichytí.
            let snap = [1.0 / 3.0, 0.5, 2.0 / 3.0].first { abs($0 - share) < 0.015 }
            self.podilKamery = snap ?? min(0.75, max(0.2, share))
        }
        nahled.onClick = { [weak self] x in
            guard let self = self, self.oznacuje else { return }
            // Při označování je okno vycentrované a může mít po stranách pruhy.
            let live = Double(self.motor.zaber.value.liveHeight)
            let ratio = Double(self.velikostOkna.width / max(1, self.velikostOkna.height))
            let shownWidth = min(1, live * ratio / Double(Rozmer.width))
            let inWindow = (x - (1 - shownWidth) / 2) / shownWidth
            guard inWindow >= 0, inWindow <= 1 else { return }
            self.rucniCara = inWindow
            self.oznacuje = false
        }

        let view = nahled
        motor.onFrame = { frame in
            DispatchQueue.main.async { view.show(frame) }
        }
        let peak = spicka
        let zapis = motor.zapis
        let handleAudio: @Sendable (CMSampleBuffer) -> Void = { sample in
            zapis.value?.append(audio: sample)
            if let level = zmerHlasitost(sample) {
                var now = peak.value
                now.left = max(now.left, level.left)
                now.right = max(now.right, level.right)
                peak.value = now
            }
        }
        zvukHandler = handleAudio
        motor.ableton.onStop = { [weak self] message in
            DispatchQueue.main.async { self?.abletonSkoncil(message) }
        }
        motor.start(fps: fps)
        zapniZvuk()

        AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
            DispatchQueue.main.async {
                self?.maKameru = ok
                self?.obnovKamery()
            }
        }
        if !maObrazovku { CGRequestScreenCaptureAccess() }

        obnov()
        let refresh = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.obnov() }
        }
        RunLoop.main.add(refresh, forMode: .common)
        timer = refresh
        let meter = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.obnovMerak() }
        }
        RunLoop.main.add(meter, forMode: .common)
        meterTimer = meter
    }

    private var zvukHandler: (@Sendable (CMSampleBuffer) -> Void)?

    // MARK: Zařízení

    private var zaneprazdneno: Bool { faze == .odpocet || faze == .nahrava || faze == .uklada }

    private func obnov() {
        if zaneprazdneno { return }
        obnovKamery()
        vstupy = ZvukovyVstup.devices()
        maObrazovku = CGPreflightScreenCaptureAccess()
        guard maObrazovku else { return }
        Task { @MainActor in
            do {
                let found = try await ZachytAbletonu.windows()
                if self.zaneprazdneno { return }
                self.okna = found
                if let current = found.first(where: { $0.id == self.oknoID }) {
                    if current.size != self.velikostOkna { self.zapniOkno() }
                } else {
                    self.oknoID = found.first?.id ?? 0
                }
            } catch {
                self.chyba = "Nejde načíst okna: \(error.localizedDescription)"
            }
        }
    }

    private func obnovKamery() {
        guard maKameru else { return }
        kamery = Kamera.devices()
        if !kamery.contains(where: { $0.id == kameraID }) {
            let saved = UserDefaults.standard.string(forKey: "kamera")
            kameraID = kamery.first(where: { $0.id == saved })?.id ?? kamery.first?.id ?? ""
        }
    }

    private func zapniKameru() {
        guard !kameraID.isEmpty else { return }
        UserDefaults.standard.set(kameraID, forKey: "kamera")
        kameraUmi60 = Kamera.supports60(kameraID)
        motor.kamera.start(deviceID: kameraID, fps: fps)
    }

    private func zmenFPS() {
        UserDefaults.standard.set(fps, forKey: "fps")
        motor.setFPS(fps)
        zapniKameru()
    }

    /// Posouvat jde jen tehdy, když je okno vyšší než záběr.
    var jdePosouvat: Bool { Double(velikostOkna.height) > vyskaZaberu + 1 }

    /// Kolik bodů výšky okna se do videa vejde.
    private var vyskaZaberu: Double {
        Double(Rozmer.height) * (1 - podilKamery) / Rozmer.pixeluNaBod
    }

    private func zapniOkno() {
        guard let target = okna.first(where: { $0.id == oknoID }) else {
            velikostOkna = .zero
            motor.ableton.stop()
            return
        }
        velikostOkna = target.size
        chyba = nil
        let scale = NSScreen.screens.map { $0.backingScaleFactor }.max() ?? 2
        motor.ableton.start(target, scale: scale)
    }

    private func zapniZvuk() {
        spicka.value = Hlasitost()
        posledniLevy = .distantPast
        posledniPravy = .distantPast
        if zdrojZvuku == zvukAbletonu {
            motor.vstup.stop()
            motor.vstup.onAudio = nil
            motor.ableton.onAudio = zvukHandler
        } else {
            motor.ableton.onAudio = nil
            motor.vstup.onAudio = zvukHandler
            let id = zdrojZvuku
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self = self, self.zdrojZvuku == id else { return }
                    if ok {
                        self.motor.vstup.start(deviceID: id)
                    } else {
                        self.chyba = "Aplikace nemá přístup ke zvukovému vstupu. Povol ho v Nastavení › Soukromí › Mikrofon."
                    }
                }
            }
        }
    }

    private func abletonSkoncil(_ message: String) {
        // Nejdřív uložit, co je nahrané, dokud známe název okna.
        if faze == .odpocet { zrusOdpocet() }
        if faze == .nahrava { zastav() }
        velikostOkna = .zero
        oknoID = 0
        chyba = "Okno Abletonu přestalo být vidět: \(message)"
    }

    // MARK: Měřák a čára

    private func obnovMerak() {
        let peak = spicka.value
        spicka.value = Hlasitost()
        hlasitost = Hlasitost(left: max(peak.left, hlasitost.left * 0.8),
                              right: max(peak.right, hlasitost.right * 0.8))
        let now = Date()
        if peak.left > 0.003 { posledniLevy = now }
        if peak.right > 0.003 { posledniPravy = now }
        let left = now.timeIntervalSince(posledniLevy) < 3
        let right = now.timeIntervalSince(posledniPravy) < 3
        zvukVPoradku = left && right
        switch (left, right) {
        case (true, true): zpravaZvuku = "Signál v pořádku"
        case (true, false): zpravaZvuku = "Hraje jen levý kanál"
        case (false, true): zpravaZvuku = "Hraje jen pravý kanál"
        default: zpravaZvuku = "Ticho, pusť něco v Abletonu"
        }
        caraNalezena = motor.ableton.latest.value?.lineX != nil
        if faze == .nahrava { cas = Int(now.timeIntervalSince(zacatek)) }
    }

    private func predejZaber() {
        nahled.split = podilKamery
        motor.zaber.value = Zaber(shift: shift, manualLine: rucniCara, marking: oznacuje,
                                  cameraShare: podilKamery)
        UserDefaults.standard.set(podilKamery, forKey: "podil")
        UserDefaults.standard.set(shift, forKey: "shift")
    }

    func hledejCaruSam() {
        rucniCara = nil
        oznacuje = false
        motor.ableton.findLineAgain()
    }

    // MARK: Nahrávání

    var muzeNahravat: Bool { faze == .pripraveno && oknoID != 0 && !kameraID.isEmpty }

    func nahraj() {
        guard muzeNahravat else { return }
        oznacuje = false
        chyba = nil
        zbyva = 3
        nastav(.odpocet)
        if spustitPrehravani { prepniDoAbletonu() }
        odpocitavani = Task { @MainActor [weak self] in
            for number in [3, 2, 1] {
                self?.zbyva = number
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
            }
            self?.zacniZapis()
        }
    }

    func zrusOdpocet() {
        odpocitavani?.cancel()
        odpocitavani = nil
        nastav(.pripraveno)
    }

    private func zacniZapis() {
        guard faze == .odpocet else { return }
        do {
            motor.zapis.value = try Zapisovac(fps: fps)
        } catch {
            chyba = "Nahrávání se nepodařilo spustit: \(error.localizedDescription)"
            nastav(.pripraveno)
            return
        }
        zacatek = Date()
        cas = 0
        nastav(.nahrava)
        if spustitPrehravani { spustAbleton() }
    }

    func zastav(_ done: (() -> Void)? = nil) {
        guard faze == .nahrava, let writer = motor.zapis.value else { done?(); return }
        motor.zapis.value = nil
        nastav(.uklada)
        let title = okna.first(where: { $0.id == oknoID })?.title ?? ""
        writer.finish { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let error = error {
                    self.chyba = "Video se nepodařilo uložit: \(error.localizedDescription)"
                    self.nastav(.pripraveno)
                } else {
                    self.nastav(.hotovo(self.presunNaPlochu(writer.url, title: title)))
                }
                done?()
            }
        }
    }

    func zahod() {
        motor.zapis.value?.cancel()
        motor.zapis.value = nil
        nastav(.pripraveno)
    }

    func dalsi() { nastav(.pripraveno) }

    private func nastav(_ new: Faze) {
        faze = new
        onFaze?(new)
    }

    private func presunNaPlochu(_ source: URL, title: String) -> URL {
        var name = title.components(separatedBy: " [").first ?? ""
        name = (name.components(separatedBy: " - Ableton").first ?? name)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name.hasPrefix("Ableton") { name = "Ableton" }
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let file = "\(name) \(format.string(from: Date())).mp4"
        let manager = FileManager.default
        // Když plocha není povolená, zkusíme složku Filmy.
        for directory in [FileManager.SearchPathDirectory.desktopDirectory, .moviesDirectory] {
            guard let folder = manager.urls(for: directory, in: .userDomainMask).first else { continue }
            let target = folder.appendingPathComponent(file)
            do {
                try manager.moveItem(at: source, to: target)
                if directory != .desktopDirectory { chyba = "Na plochu se zapsat nedalo, video je ve složce Filmy." }
                return target
            } catch { continue }
        }
        chyba = "Video se nepodařilo přesunout na plochu. Otevři ho přes Ukázat ve Finderu a ulož si ho."
        return source
    }

    // MARK: Spuštění přehrávání

    private func pozadejOvladani() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func prepniDoAbletonu() {
        guard let pid = okna.first(where: { $0.id == oknoID })?.pid else { return }
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
    }

    private func spustAbleton() {
        guard let pid = okna.first(where: { $0.id == oknoID })?.pid else { return }
        guard AXIsProcessTrusted() else {
            chyba = "Přehrávání spusť ručně. Automatické spuštění potřebuje povolení v Nastavení › Soukromí › Zpřístupnění."
            return
        }
        let space: CGKeyCode = 49
        CGEvent(keyboardEventSource: nil, virtualKey: space, keyDown: true)?.postToPid(pid)
        CGEvent(keyboardEventSource: nil, virtualKey: space, keyDown: false)?.postToPid(pid)
    }

    func otevriNastaveni(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

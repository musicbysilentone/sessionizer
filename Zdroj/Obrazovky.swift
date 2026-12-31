import AppKit
import AVKit
import SwiftUI

private func barva(_ hex: UInt32) -> Color {
    Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
}

// Stejné barvy jako VOCALIZER.
private let podklad = barva(0x0B0A10)
private let panelBarva = barva(0x14111C)
private let okraj = barva(0x2A2238)
private let drazka = barva(0x221B2E)
private let akcent = barva(0x8B5CF6)
private let tlacitko = barva(0x7C3AED)
private let svetla = barva(0xEDE9FE)
private let tlumena = barva(0xA39BB8)
private let merakBarva = barva(0xA78BFA)
private let varovani = barva(0xF9A8D4)

/// Přijme kliknutí i tehdy, když je v popředí Ableton.
final class KlikaciView<Obsah: View>: NSHostingView<Obsah> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Svislý posuvník, 0 nahoře, 1 dole.
@MainActor
struct SvislyPosuvnik: View {
    @Binding var value: Double
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            Capsule().fill(drazka).frame(width: 6, height: height)
            Circle().fill(akcent).frame(width: 18, height: 18).offset(y: CGFloat(value) * (height - 18))
        }
        .frame(width: 24, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            value = min(1, max(0, Double((drag.location.y - 9) / (height - 18))))
        })
        .accessibilityElement()
        .accessibilityLabel("Posun stop nahoru a dolů")
        .accessibilityValue("\(Int(value * 100)) %")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(1, value + 0.05)
            case .decrement: value = max(0, value - 0.05)
            @unknown default: break
            }
        }
    }
}

/// Živý náhled výsledného videa.
final class NahledView: NSView {
    var onDrag: ((CGFloat) -> Void)?
    var onClick: ((Double) -> Void)?
    var onSplit: ((Double) -> Void)?
    /// Jakou část náhledu shora zabírá kamera.
    var split = 1.0 / 3.0 { didSet { if split != oldValue { window?.invalidateCursorRects(for: self) } } }
    private var movingSplit = false
    // Držíme i předchozí snímek, aby se nepřepsal, dokud je na obrazovce.
    private var shown: [CVPixelBuffer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func show(_ frame: CVPixelBuffer) {
        guard window != nil, let surface = CVPixelBufferGetIOSurface(frame)?.takeUnretainedValue() else { return }
        shown.append(frame)
        if shown.count > 3 { shown.removeFirst() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = surface
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let border = bounds.height * CGFloat(1 - split)
        movingSplit = abs(point.y - border) < 10
        if !movingSplit, bounds.width > 0, point.y < border { onClick?(Double(point.x / bounds.width)) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard movingSplit else {
            onDrag?(event.deltaY)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.height > 0 { onSplit?(Double(1 - point.y / bounds.height)) }
    }

    override func mouseUp(with event: NSEvent) { movingSplit = false }

    override func resetCursorRects() {
        let border = bounds.height * CGFloat(1 - split)
        addCursorRect(NSRect(x: 0, y: border - 10, width: bounds.width, height: 20), cursor: .resizeUpDown)
    }

    override var mouseDownCanMoveWindow: Bool { false }
}

@MainActor
struct Nahled: NSViewRepresentable {
    let view: NahledView
    func makeNSView(context: Context) -> NahledView { view }
    func updateNSView(_ nsView: NahledView, context: Context) {}
}

@MainActor
struct Prehravac: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = AVPlayer(url: url)
        view.controlsStyle = .floating
        return view
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {}
    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) { nsView.player?.pause() }
}

@MainActor
struct HlavniObrazovka: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 0) {
            hlavicka
            obsah
        }
        .background(RadialGradient(colors: [akcent.opacity(0.14), .clear], center: .top, startRadius: 0, endRadius: 520))
        .background(podklad)
        .foregroundColor(svetla)
        .font(.system(size: 14))
        .preferredColorScheme(.dark)
        .tint(akcent)
    }

    private var hlavicka: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(barva(0x1A1426))
                RoundedRectangle(cornerRadius: 7).stroke(akcent, lineWidth: 1.5)
                Path { path in
                    // Zvuková vlna s čárou přehrávání uprostřed.
                    let bars: [(CGFloat, CGFloat)] = [(5.5, 2), (9.25, 4.5), (13, 8), (16.75, 4.5), (20.5, 2)]
                    for (x, half) in bars {
                        path.move(to: CGPoint(x: x, y: 13 - half))
                        path.addLine(to: CGPoint(x: x, y: 13 + half))
                    }
                }
                .stroke(akcent, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
            .frame(width: 26, height: 26)
            Text("SESSIONIZER").font(.system(size: 17, weight: .bold)).kerning(2)
            Spacer()
        }
        .padding(.horizontal, 28)
        .frame(width: 920, height: 44)
        .background(barva(0x0E0C14))
        .overlay(Rectangle().fill(drazka).frame(height: 1), alignment: .bottom)
    }

    private var obsah: some View {
        HStack(alignment: .top, spacing: 0) {
            levaStrana
                .frame(width: 360, height: 640)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 13)
                    .stroke(akcent, lineWidth: model.faze == .nahrava ? 3 : 0).padding(-5))
            posuvnik.frame(width: 48, height: 640, alignment: .bottom)
            VStack(alignment: .leading, spacing: 16) { pravaStrana }
                .frame(width: 420, height: 604, alignment: .topLeading)
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 12).fill(panelBarva))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(okraj, lineWidth: 1))
        }
        .padding(28)
    }

    @ViewBuilder private var levaStrana: some View {
        if case .hotovo(let url) = model.faze {
            Prehravac(url: url).id(url)
        } else {
            Nahled(view: model.nahled)
                .overlay(alignment: .top) {
                    // Úchyt hranice, ve videu není.
                    if model.faze == .pripraveno {
                        Capsule().fill(akcent).frame(width: 56, height: 6)
                            .overlay(Capsule().stroke(podklad, lineWidth: 1))
                            .offset(y: 640 * CGFloat(model.podilKamery) - 3)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    @ViewBuilder private var posuvnik: some View {
        if case .hotovo = model.faze {
            Color.clear
        } else {
            SvislyPosuvnik(value: $model.shift, height: 640 * CGFloat(1 - model.podilKamery) - 8)
                .disabled(!model.jdePosouvat)
                .help("Posun stop nahoru a dolů")
        }
    }

    @ViewBuilder private var pravaStrana: some View {
        switch model.faze {
        case .pripraveno: pripraveno
        case .odpocet: odpocet
        case .nahrava, .uklada: nahrava
        case .hotovo(let url): hotovo(url)
        }
    }

    // MARK: Připraveno

    @ViewBuilder private var pripraveno: some View {
        Group {
            VStack(alignment: .leading, spacing: 4) {
                Text("Připraveno").font(.system(size: 26, weight: .semibold))
                Text("Vlevo vidíš přesně to, co bude ve videu. Tažením posuneš záběr Abletonu nahoru a dolů, úchytem změníš velikost kamery.")
                    .foregroundColor(tlumena).fixedSize(horizontal: false, vertical: true)
            }
            if !model.maObrazovku {
                povoleni("Povol nahrávání obrazovky a pak aplikaci ukonči a znovu otevři.", "Privacy_ScreenCapture")
            }
            if !model.maKameru {
                povoleni("Povol aplikaci kameru a pak ji znovu otevři.", "Privacy_Camera")
            }
            pole("Kamera") {
                Picker("Kamera", selection: $model.kameraID) {
                    if model.kamery.isEmpty { Text("Žádná kamera").tag("") }
                    ForEach(model.kamery) { Text($0.name).tag($0.id) }
                }
            }
            pole("Okno Abletonu") {
                Picker("Okno Abletonu", selection: $model.oknoID) {
                    if model.okna.isEmpty { Text("Otevři Ableton Live").tag(CGWindowID(0)) }
                    ForEach(model.okna) { Text($0.title.isEmpty ? "Ableton Live" : $0.title).tag($0.id) }
                }
            }
            pole("Zvuk") {
                Picker("Zvuk", selection: $model.zdrojZvuku) {
                    Text("Jen z Abletonu").tag(zvukAbletonu)
                    ForEach(model.vstupy) { Text("Záloha, loopback: \($0.name)").tag($0.id) }
                }
            }
        }
        Group {
            merak
            cara
            pole("Kamera zabírá") {
                Picker("Kamera zabírá", selection: $model.podilKamery) {
                    Text("Třetinu").tag(1.0 / 3.0)
                    Text("Půlku").tag(0.5)
                    Text("Dvě třetiny").tag(2.0 / 3.0)
                }
                .pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 6) {
                pole("Snímky za vteřinu") {
                    Picker("Snímky za vteřinu", selection: $model.fps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .pickerStyle(.segmented)
                }
                if model.fps == 60 && !model.kameraUmi60 {
                    Text("Tahle kamera 60 fps neumí. Plynulejší bude jen Ableton.").foregroundColor(tlumena)
                }
            }
            Toggle("Spustit zároveň přehrávání v Abletonu", isOn: $model.spustitPrehravani)
        }
        chybaText
        Spacer(minLength: 0)
        VStack(spacing: 8) {
            velke("Nahrát video", "circle.fill", tlacitko, Color.white) { model.nahraj() }
                .disabled(!model.muzeNahravat)
                .opacity(model.muzeNahravat ? 1 : 0.45)
                .keyboardShortcut("r", modifiers: .command)
            Text("Uloží se na plochu jako MP4, 1080 × 1920").foregroundColor(tlumena)
                .frame(maxWidth: .infinity)
        }
    }

    private var cara: some View {
        HStack(spacing: 8) {
            Text("Čára").fontWeight(.semibold)
            Text(stavCary).foregroundColor(tlumena)
            Spacer()
            if model.oznacuje {
                Button("Zrušit") { model.oznacuje = false }
            } else {
                if model.rucniCara != nil {
                    Button("Hledat automaticky") { model.hledejCaruSam() }
                }
                Button("Označit ručně") { model.oznacuje = true }.disabled(model.oknoID == 0)
            }
        }
    }

    private var stavCary: String {
        if model.oznacuje { return "Klikni na ni v náhledu" }
        if model.rucniCara != nil { return "Označená ručně" }
        return model.caraNalezena ? "Nalezena" : "Pusť přehrávání"
    }

    // MARK: Odpočítávání

    @ViewBuilder private var odpocet: some View {
        Text("Začínám za").font(.system(size: 26, weight: .semibold))
        Text("\(model.zbyva)").font(.system(size: 88, weight: .regular, design: .monospaced))
        merak
        Spacer(minLength: 0)
        velke("Zrušit", "xmark", svetla, podklad) { model.zrusOdpocet() }
            .keyboardShortcut(.cancelAction)
    }

    // MARK: Nahrává se

    @ViewBuilder private var nahrava: some View {
        HStack(spacing: 12) {
            Circle().fill(akcent).frame(width: 14, height: 14)
            Text(model.faze == .uklada ? "Ukládá se" : "Nahrává se").font(.system(size: 26, weight: .semibold))
        }
        Text(casText(model.cas)).font(.system(size: 88, weight: .regular, design: .monospaced)).monospacedDigit()
        merak
        Text("Stopy můžeš posouvat nahoru a dolů i teď, posun bude ve videu vidět. Do Abletonu raději neklikej, posun by se mohl zastavit.")
            .foregroundColor(tlumena).fixedSize(horizontal: false, vertical: true)
        chybaText
        Spacer(minLength: 0)
        VStack(spacing: 12) {
            velke("Zastavit a uložit", "stop.fill", svetla, podklad) { model.zastav() }
            Button("Zahodit nahrávku") { model.zahod() }.buttonStyle(.plain).padding(10)
        }
        .disabled(model.faze == .uklada)
    }

    // MARK: Hotovo

    @ViewBuilder private func hotovo(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Video je hotové").font(.system(size: 26, weight: .semibold))
            Text("Přehraj si ho vlevo, nebo ho rovnou pošli dál.").foregroundColor(tlumena)
        }
        Divider()
        radek("Soubor", url.lastPathComponent)
        radek("Složka", url.deletingLastPathComponent().lastPathComponent)
        radek("Délka", casText(model.cas))
        radek("Rozměr", "1080 × 1920 (9:16)")
        Divider()
        chybaText
        Spacer(minLength: 0)
        VStack(spacing: 12) {
            velke("Ukázat ve Finderu", "folder", svetla, podklad) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            Button("Nahrát další") { model.dalsi() }.controlSize(.large)
        }
    }

    // MARK: Součásti

    private func pole<Obsah: View>(_ title: String, @ViewBuilder _ content: () -> Obsah) -> some View {
        HStack {
            Text(title).fontWeight(.semibold).frame(width: 140, alignment: .leading)
            content().labelsHidden().frame(maxWidth: .infinity)
        }
    }

    private var merak: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Hlasitost").fontWeight(.semibold)
                Spacer()
                Text(model.zpravaZvuku).foregroundColor(model.zvukVPoradku ? tlumena : varovani)
            }
            pruh(model.hlasitost.left)
            pruh(model.hlasitost.right)
        }
        .accessibilityElement(children: .combine)
    }

    private func pruh(_ level: Float) -> some View {
        let db = 20 * log10(max(Double(level), 0.001))
        let part = min(1, max(0, (db + 60) / 60))
        return ZStack(alignment: .leading) {
            Capsule().fill(drazka)
            Capsule().fill(merakBarva).frame(width: 420 * CGFloat(part))
        }
        .frame(width: 420, height: 6)
    }

    private func povoleni(_ text: String, _ pane: String) -> some View {
        HStack {
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Otevřít nastavení") { model.otevriNastaveni(pane) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(podklad))
    }

    @ViewBuilder private var chybaText: some View {
        if let chyba = model.chyba {
            Text(chyba).foregroundColor(varovani).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private func radek(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(name).foregroundColor(tlumena).frame(width: 88, alignment: .leading)
            Text(value).textSelection(.enabled)
        }
    }

    private func velke(_ title: String, _ icon: String, _ fill: Color, _ text: Color,
                       _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 18, weight: .semibold))
            .foregroundColor(text)
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .background(RoundedRectangle(cornerRadius: 14).fill(fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

func casText(_ seconds: Int) -> String {
    String(format: "%d:%02d", seconds / 60, seconds % 60)
}

/// Velké odpočítávání přes celou obrazovku, nad všemi okny.
@MainActor
struct Odpocitavani: View {
    @ObservedObject var model: Model

    var body: some View {
        ZStack {
            Circle().fill(podklad.opacity(0.86))
            Circle().stroke(akcent, lineWidth: 6)
            Text("\(model.zbyva)").font(.system(size: 220, weight: .bold, design: .rounded)).foregroundColor(svetla)
        }
        .frame(width: 360, height: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Malý panel, který při nahrávání plave nad ostatními okny.
@MainActor
struct MaleOvladani: View {
    @ObservedObject var model: Model

    var body: some View {
        HStack(spacing: 14) {
            Circle().fill(akcent).frame(width: 12, height: 12)
            Text(casText(model.cas)).font(.system(size: 24, weight: .medium, design: .monospaced))
            Text(model.zpravaZvuku).foregroundColor(model.zvukVPoradku ? tlumena : varovani)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Zastavit a uložit") { model.zastav() }.controlSize(.large)
        }
        .foregroundColor(svetla)
        .padding(.horizontal, 20)
        .frame(width: 480, height: 72)
        .background(RoundedRectangle(cornerRadius: 18).fill(podklad))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(okraj, lineWidth: 1))
        .preferredColorScheme(.dark)
    }
}

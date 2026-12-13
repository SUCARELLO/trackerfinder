import SwiftUI

@main
struct TrackerFinderApp: App {
    var body: some Scene { WindowGroup { RootView() } }
}

// 0 = sconosciuto, 4 = vicinissimo
func proximity(_ meters: Double?) -> Int {
    guard let m = meters else { return 0 }
    return m < 1 ? 4 : m < 3 ? 3 : m < 8 ? 2 : 1
}

func meterText(_ meters: Double?) -> String {
    guard let m = meters else { return "n/d" }
    if m > 30 { return "> 30 m" }
    return "~" + m.formatted(.number.precision(.fractionLength(m < 10 ? 1 : 0))) + " m"
}

struct RootView: View {
    @StateObject private var scanner = Scanner()
    @State private var showAll = false
    @State private var hideKnown = false

    private func isMine(_ t: Tag) -> Bool { scanner.mine.contains(t.id.uuidString) }

    // Già in ordine di distanza
    private var list: [Ranked] {
        scanner.ranking.filter { showAll || $0.tag.kind != .other || isMine($0.tag) }
    }

    var body: some View {
        NavigationStack {
            List {
                if scanner.bluetoothOff {
                    Label("Attiva il Bluetooth e consenti l’accesso all’app", systemImage: "exclamationmark.triangle")
                }
                section("Dal più vicino", list.filter { !$0.tag.connected && !(hideKnown && isMine($0.tag)) })
                if !hideKnown {
                    section("Connessi a questo dispositivo", list.filter { $0.tag.connected })
                }
                Section {
                    Picker("Ambiente", selection: $scanner.pathLoss) {
                        Text("All’aperto").tag(2.0)
                        Text("In casa").tag(2.5)
                        Text("Molti ostacoli").tag(3.2)
                    }
                    Toggle("Nascondi miei e connessi", isOn: $hideKnown)
                    Toggle("Mostra tutti i dispositivi BLE", isOn: $showAll)
                }
            }
            .navigationTitle("Trova tag")
            .navigationDestination(for: UUID.self) { DetailView(scanner: scanner, id: $0) }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [Ranked]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    NavigationLink(value: item.id) {
                        HStack {
                            Image(systemName: "cellularbars", variableValue: Double(proximity(item.meters)) / 4)
                                .font(.title2)
                            VStack(alignment: .leading) {
                                Text(item.tag.kind.rawValue + (isMine(item.tag) ? " ★" : "")).font(.headline)
                                Text(subtitle(item.tag)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(meterText(item.meters)).monospacedDigit()
                        }
                    }
                }
            }
        }
    }

    private func subtitle(_ t: Tag) -> String {
        let state = t.separated.map { $0 ? "separato dal proprietario" : "non separato" }
        return [t.peripheral.name, String(t.id.uuidString.prefix(4)), state]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

struct DetailView: View {
    @ObservedObject var scanner: Scanner
    let id: UUID
    private let words = ["Nessun segnale", "Lontano", "Tiepido", "Vicino", "Ci sei"]
    private let colors: [Color] = [.gray, .blue, .teal, .orange, .red]

    var body: some View {
        if let tag = scanner.tags[id] {
            let meters = scanner.distance(tag)
            let level = proximity(meters)
            ScrollView {
                VStack(spacing: 20) {
                    ZStack {
                        Circle().stroke(.quaternary, lineWidth: 2)
                        Circle().fill(colors[level]).scaleEffect(0.2 + 0.2 * Double(level))
                    }
                    .frame(width: 240, height: 240)
                    .animation(.easeOut, value: level)

                    Text(words[level]).font(.largeTitle.bold())
                    Text(meterText(meters)).font(.title).monospacedDigit()
                    if let r = tag.rssi { Text("\(Int(r)) dBm").foregroundStyle(.secondary) }

                    Button("Fai suonare", systemImage: "speaker.wave.3.fill") { scanner.ring(tag) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    Button("Calibra: ora è a 1 m", systemImage: "ruler") { scanner.calibrate(tag) }
                        .buttonStyle(.bordered)
                    Text(scanner.status)

                    if tag.separated == false {
                        Text("Il tag non risulta separato dal proprietario: probabilmente rifiuterà il suono. Se è tuo, usa Dov’è o Find Hub.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("Contrassegna come mio", isOn: Binding(
                        get: { scanner.mine.contains(id.uuidString) },
                        set: { _ in scanner.toggleMine(id) }))
                }
                .padding()
            }
            .navigationTitle(tag.kind.rawValue)
            .sensoryFeedback(.impact, trigger: level)
            .onAppear { scanner.status = "" }
        } else {
            ContentUnavailableView("Segnale perso", systemImage: "antenna.radiowaves.left.and.right.slash",
                description: Text("Il tag è fuori portata o ha cambiato identificativo. Torna all’elenco."))
        }
    }
}

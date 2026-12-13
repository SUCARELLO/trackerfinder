import Combine
import CoreBluetooth
import Foundation

enum Kind: String {
    case airTag = "AirTag", findMy = "Apple Find My", findHub = "Google Find Hub"
    case smartTag = "Samsung SmartTag", tile = "Tile", chipolo = "Chipolo"
    case dult = "Tracker DULT", findMe = "iTag / Find Me"
    case connected = "Dispositivo connesso", other = "Altro BLE"
}

struct Tag: Identifiable {
    let peripheral: CBPeripheral
    var kind: Kind
    var separated: Bool?
    var rssi: Double?
    var samples: [Double] = []
    var seen = Date()
    var connected = false
    var id: UUID { peripheral.identifier }
}

struct Ranked: Identifiable {
    let tag: Tag
    let meters: Double?
    var id: UUID { tag.id }
}

func classify(_ ad: [String: Any], name: String?) -> (Kind, Bool?) {
    // Apple: 4C 00 12 <19 = separato, 02 = col proprietario> <stato>
    if let m = ad[CBAdvertisementDataManufacturerDataKey] as? Data {
        let b = [UInt8](m)
        if b.count > 4, b[0] == 0x4C, b[1] == 0, b[2] == 0x12 {
            let separated = b[3] == 0x19
            switch (b[4] >> 4) & 0x03 {
            case 1: return (.airTag, separated)
            case 2: return (.findMy, separated)
            default: return (.other, separated) // iPhone, Mac, AirPods
            }
        }
    }
    let data = ad[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
    // Google Find Hub: frame 0x40 (normale) o 0x41 (separato)
    if let frame = data[CBUUID(string: "FEAA")]?.first, frame == 0x40 || frame == 0x41 {
        return (.findHub, frame == 0x41)
    }
    let uuids = Set((ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) + data.keys)
    func has(_ list: String...) -> Bool { list.contains { uuids.contains(CBUUID(string: $0)) } }
    if has("FD5A") { return (.smartTag, nil) }
    if has("FEED", "FEEC") { return (.tile, nil) }
    if has("FE33") { return (.chipolo, nil) }
    if has("FCB2") { return (.dult, nil) }
    if has("1802") || name?.lowercased().contains("itag") == true { return (.findMe, nil) }
    return (.other, nil)
}

final class Scanner: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var tags: [UUID: Tag] = [:]
    @Published var status = ""
    @Published var bluetoothOff = false
    @Published var mine = Set(UserDefaults.standard.stringArray(forKey: "mine") ?? [])
    @Published var ranking: [Ranked] = []
    // Esponente di attenuazione: 2 all'aperto, di più con ostacoli
    @Published var pathLoss: Double = UserDefaults.standard.object(forKey: "pathLoss") as? Double ?? 2.5 {
        didSet { UserDefaults.standard.set(pathLoss, forKey: "pathLoss") }
    }

    private var central: CBCentralManager!
    private var ringing: CBPeripheral?
    private var session = UUID()
    private var pending = 0
    private var found: [CBUUID: CBCharacteristic] = [:]
    private var command: (CBCharacteristic, Data)?

    // In ordine di priorità
    private static let sounds: [(CBUUID, [UInt8])] = [
        (CBUUID(string: "8E0C0001-1D68-FB92-BF61-48377421680E"), [0x00, 0x03]),       // DULT: Find My e Find Hub
        (CBUUID(string: "4F860003-943B-49EF-BED4-2F730304427A"), [0x01, 0x00, 0x03]), // accessori Find My
        (CBUUID(string: "7DFC9001-7D1C-4951-86AA-8D9728F8D66C"), [0xAF]),             // AirTag
        (CBUUID(string: "2A06"), [0x02])                                              // iTag / Find Me
    ]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.rank()
        }
    }

    func toggleMine(_ id: UUID) {
        if mine.remove(id.uuidString) == nil { mine.insert(id.uuidString) }
        UserDefaults.standard.set(Array(mine), forKey: "mine")
    }

    // RSSI atteso a 1 m per questo tipo di tag (-59 dBm se non calibrato)
    private func reference(_ kind: Kind) -> Double {
        UserDefaults.standard.object(forKey: "ref-\(kind.rawValue)") as? Double ?? -59
    }

    // Modello log-distanza: d = 10^((riferimento - RSSI) / (10 n))
    func distance(_ tag: Tag) -> Double? {
        guard !tag.connected, let rssi = tag.rssi else { return nil }
        return pow(10, (reference(tag.kind) - rssi) / (10 * pathLoss))
    }

    func calibrate(_ tag: Tag) {
        guard let rssi = tag.rssi else { return }
        UserDefaults.standard.set(rssi, forKey: "ref-\(tag.kind.rawValue)")
        status = "Calibrato: \(Int(rssi)) dBm a 1 m"
    }

    // Dal più vicino al più lontano; senza distanza in fondo
    private func rank() {
        ranking = tags.values
            .map { Ranked(tag: $0, meters: distance($0)) }
            .sorted { ($0.meters ?? Double.infinity, $0.id.uuidString) < ($1.meters ?? Double.infinity, $1.id.uuidString) }
    }

    // Aggiorna i connessi al sistema e rimuove i segnali vecchi
    private func refresh() {
        guard central.state == .poweredOn else { return }
        let services = ["1800", "180A", "180F", "1802", "FD44", "FE2C", "FEED"].map { CBUUID(string: $0) }
        let linked = central.retrieveConnectedPeripherals(withServices: services)
            .filter { $0.identifier != ringing?.identifier }
        let ids = Set(linked.map(\.identifier))
        for p in linked where tags[p.identifier] == nil {
            tags[p.identifier] = Tag(peripheral: p, kind: .connected)
        }
        for (id, tag) in tags {
            tags[id]?.connected = ids.contains(id)
            if !ids.contains(id), id != ringing?.identifier, Date().timeIntervalSince(tag.seen) > 60 {
                tags[id] = nil
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothOff = central.state != .poweredOn
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let value = rssi.doubleValue
        guard value < 0 else { return } // 127 = non disponibile
        let (kind, separated) = classify(advertisementData, name: peripheral.name)
        var tag = tags[peripheral.identifier] ?? Tag(peripheral: peripheral, kind: kind)
        if kind != .other { tag.kind = kind; tag.separated = separated }
        // Mediana degli ultimi 9 campioni, per smorzare i picchi
        if Date().timeIntervalSince(tag.seen) > 10 { tag.samples = [] }
        tag.samples = Array((tag.samples + [value]).suffix(9))
        tag.rssi = tag.samples.sorted()[tag.samples.count / 2]
        tag.seen = Date()
        tags[peripheral.identifier] = tag
    }

    func ring(_ tag: Tag) {
        if let old = ringing { central.cancelPeripheralConnection(old) }
        ringing = tag.peripheral
        found = [:]
        command = nil
        status = "Connessione…"
        tag.peripheral.delegate = self
        central.connect(tag.peripheral)
        let current = UUID()
        session = current
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            guard let self, self.session == current, let p = self.ringing else { return }
            if p.state != .connected { self.status = "Non raggiungibile: avvicinati e riprova" }
            self.central.cancelPeripheralConnection(p)
            self.ringing = nil
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        status = "Connessione non riuscita"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        pending = peripheral.services?.count ?? 0
        if pending == 0 { status = "Nessun comando sonoro disponibile" }
        peripheral.services?.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        service.characteristics?.forEach { found[$0.uuid] = $0 }
        pending -= 1
        guard pending == 0 else { return }
        for (uuid, bytes) in Self.sounds {
            guard let ch = found[uuid] else { continue }
            command = (ch, Data(bytes))
            if ch.properties.contains(.indicate) || ch.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: ch)
            } else {
                send(peripheral)
            }
            return
        }
        status = "Questo dispositivo non offre un comando sonoro pubblico"
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        send(peripheral)
    }

    private func send(_ peripheral: CBPeripheral) {
        guard let cmd = command else { return }
        let (ch, data) = cmd
        command = nil
        status = "Comando inviato: ascolta"
        peripheral.writeValue(data, for: ch, type: ch.properties.contains(.write) ? .withResponse : .withoutResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if error != nil { status = "Comando rifiutato (tag vicino al proprietario?)" }
    }

    // Risposta DULT: 02 03, opcode richiesto, esito (00 00 = ok)
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let b = characteristic.value.map({ [UInt8]($0) }),
              b.count >= 6, b[0] == 0x02, b[1] == 0x03 else { return }
        status = b[4] == 0 && b[5] == 0 ? "Il tag sta suonando" : "Il tag ha rifiutato il comando"
    }
}

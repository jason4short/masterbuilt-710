import Foundation

/// All temperatures in the app are °F. The MQTT transport converts if the smoker reports °C.

enum FoodType: String, Codable, CaseIterable, Identifiable {
    case chicken, turkey, porkShoulder, porkLoin, ribs, brisket, beefRoast, salmon, sausage, custom

    var id: String { rawValue }

    var name: String {
        switch self {
        case .chicken: "Chicken"
        case .turkey: "Turkey"
        case .porkShoulder: "Pork shoulder"
        case .porkLoin: "Pork loin"
        case .ribs: "Ribs"
        case .brisket: "Brisket"
        case .beefRoast: "Beef roast"
        case .salmon: "Salmon"
        case .sausage: "Sausage"
        case .custom: "Other"
        }
    }

    var emoji: String {
        switch self {
        case .chicken: "🐔"
        case .turkey: "🦃"
        case .porkShoulder: "🐖"
        case .porkLoin: "🥓"
        case .ribs: "🍖"
        case .brisket: "🐄"
        case .beefRoast: "🥩"
        case .salmon: "🐟"
        case .sausage: "🌭"
        case .custom: "🍽️"
        }
    }

    /// How it looks sitting on a rack in the cabinet drawing.
    var cookedEmoji: String {
        switch self {
        case .chicken, .turkey: "🍗"
        case .porkShoulder, .ribs: "🍖"
        case .brisket, .beefRoast: "🥩"
        case .porkLoin: "🥓"
        case .salmon: "🐟"
        case .sausage: "🌭"
        case .custom: "🍽️"
        }
    }

    var doneTempF: Double {
        switch self {
        case .chicken, .turkey: 165
        case .porkShoulder, .brisket: 203
        case .porkLoin, .salmon: 145
        case .ribs: 198
        case .beefRoast: 135
        case .sausage: 160
        case .custom: 165
        }
    }

    var doneNote: String {
        switch self {
        case .chicken, .turkey: "USDA safe minimum for poultry is 165°F in the thickest part."
        case .porkShoulder: "Pulls apart around 195–205°F."
        case .brisket: "Probe-tender around 200–205°F. Expect a stall near 160°F."
        case .porkLoin: "USDA: 145°F, then rest 3 minutes."
        case .ribs: "Around 195–203°F, or when they bend and crack."
        case .beefRoast: "130–135°F is medium-rare. USDA minimum is 145°F."
        case .salmon: "USDA: 145°F."
        case .sausage: "160°F for ground pork or beef, 165°F for poultry."
        case .custom: ""
        }
    }

    /// Where probes usually go in this cut, with each spot's done temperature.
    var probeSpots: [(name: String, targetF: Double)] {
        switch self {
        case .chicken, .turkey: [("Breast", 165), ("Thigh", 175)]
        case .brisket: [("Flat", 203), ("Point", 203)]
        case .porkShoulder: [("Center", 203), ("Edge", 203)]
        case .ribs: [("Meat", 198)]
        default: [("Center", doneTempF)]
        }
    }

    /// How strongly the cut stalls from evaporative cooling (0 = not at all). Demo only.
    var stallStrength: Double {
        switch self {
        case .brisket: 1
        case .porkShoulder: 0.8
        case .ribs: 0.3
        default: 0
        }
    }
}

struct Preset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var emoji: String
    var targetF: Double

    static let defaults: [Preset] = [
        Preset(name: "Chicken", emoji: "🐔", targetF: 275),
        Preset(name: "Brisket", emoji: "🐄", targetF: 225),
        Preset(name: "Pork", emoji: "🐖", targetF: 225),
        Preset(name: "Ribs", emoji: "🍖", targetF: 250),
    ]
}

/// One probe stuck in a food: which jack, where in the food, and its own done temperature.
struct FoodProbe: Codable, Identifiable, Equatable {
    var id = UUID()
    var number: Int      // jack 1...4
    var spot: String     // "Breast", "Thigh", "Flat", ...
    var targetF: Double
    var nearFired = false
    var doneFired = false

    var name: String { spot.isEmpty ? "Probe \(number)" : spot }
}

struct FoodItem: Identifiable, Equatable {
    var id = UUID()
    var type: FoodType
    var label = ""
    var weightLb: Double
    var rack: Int
    var probes: [FoodProbe] = []
    /// Default done temperature for new probes, and what's shown with no probe.
    var targetF: Double
    var nearAlarm = true
    var nearOffsetF: Double = 10
    var doneAlarm = true

    var title: String {
        let weight = weightLb.formatted(.number.precision(.fractionLength(0...1)))
        return "\(weight) lb \(label.isEmpty ? type.name.lowercased() : label)"
    }

    /// Done when every probe in it is done.
    var isDone: Bool { !probes.isEmpty && probes.allSatisfy(\.doneFired) }

    /// A new probe for this food on `number`, at the next suggested spot not already used.
    func newProbe(number: Int) -> FoodProbe {
        let used = Set(probes.map(\.spot))
        let spot = type.probeSpots.first { !used.contains($0.name) }
        return FoodProbe(number: number, spot: spot?.name ?? "", targetF: spot?.targetF ?? targetF)
    }
}

extension FoodItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, type, label, weightLb, rack, probes, targetF, nearAlarm, nearOffsetF, doneAlarm
        case probe // v0: a single probe number
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        type = try c.decode(FoodType.self, forKey: .type)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        weightLb = try c.decode(Double.self, forKey: .weightLb)
        rack = try c.decode(Int.self, forKey: .rack)
        targetF = try c.decode(Double.self, forKey: .targetF)
        nearAlarm = try c.decodeIfPresent(Bool.self, forKey: .nearAlarm) ?? true
        nearOffsetF = try c.decodeIfPresent(Double.self, forKey: .nearOffsetF) ?? 10
        doneAlarm = try c.decodeIfPresent(Bool.self, forKey: .doneAlarm) ?? true
        if let probes = try c.decodeIfPresent([FoodProbe].self, forKey: .probes) {
            self.probes = probes
        } else if let number = try c.decodeIfPresent(Int.self, forKey: .probe) {
            probes = [FoodProbe(number: number, spot: type.probeSpots.first?.name ?? "", targetF: targetF)]
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(label, forKey: .label)
        try c.encode(weightLb, forKey: .weightLb)
        try c.encode(rack, forKey: .rack)
        try c.encode(probes, forKey: .probes)
        try c.encode(targetF, forKey: .targetF)
        try c.encode(nearAlarm, forKey: .nearAlarm)
        try c.encode(nearOffsetF, forKey: .nearOffsetF)
        try c.encode(doneAlarm, forKey: .doneAlarm)
    }
}

enum ControllerMode: String, Codable, CaseIterable {
    case pid, onOff
}

/// Gains are in % of heater output, so they read the same whatever the window length.
struct PIDSettings: Codable, Equatable {
    var mode: ControllerMode = .pid
    // Defaults match the firmware (heater.rs DEFAULT_TUNING), fitted to the first real heat test.
    var kp: Double = 3        // % per °F of error
    var ki: Double = 0.35     // % per °F·min of accumulated error
    var kd: Double = 5        // % per °F/min of rate (firmware smooths the rate over 30 s)
    var windowS: Double = 120 // time-proportioning window: caps the relay at ~30 cycles/hour
    var minSwitchS: Double = 10 // shortest on or off pulse; duty below ~8% / above ~92% snaps to 0 / 100
}

enum ConnectionMode: String, Codable, CaseIterable {
    case demo, mqtt, direct
}

struct BrokerSettings: Codable, Equatable {
    var host = ""
    var port = 1883
    var username = ""
    var topicRoot = "masterbuilt/710"
}

struct AlarmSettings: Codable, Equatable {
    var smokeTrayEnabled = true
    var smokeTrayMinutes: Double = 25
    var defaultNearOffsetF: Double = 10
    var keepWarmEnabled = false
    var keepWarmF: Double = 150
}

struct DemoSettings: Codable, Equatable {
    var speed: Double = 20
    var ambientF: Double = 60
}

extension Double {
    /// "225°"
    var degrees: String { "\(Int(rounded()))°" }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let minutes = max(0, Int((seconds / 60).rounded()))
    return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
}

/// Count-up cook timer. Elapsed time = `accumulated` plus the running stretch since `startedAt`.
struct CookTimer: Codable, Equatable {
    var startedAt: Date?
    var accumulated: TimeInterval = 0
    /// The smoker power-on this timer was started for, so each cold start resets it once.
    var powerOnAt: Date?

    var isRunning: Bool { startedAt != nil }

    func elapsed(at now: Date) -> TimeInterval {
        accumulated + (startedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    mutating func start(at now: Date = Date()) {
        if startedAt == nil { startedAt = now }
    }

    mutating func stop(at now: Date = Date()) {
        accumulated = elapsed(at: now)
        startedAt = nil
    }

    mutating func reset() { self = CookTimer() }

    /// A cold start: restart from zero at the moment the smoker powered on, unless this
    /// power-on (within a minute) already did, so a reconnect doesn't wipe a stop or reset.
    mutating func restart(forPowerOnAt on: Date) {
        if let powerOnAt, abs(powerOnAt.timeIntervalSince(on)) < 60 { return }
        self = CookTimer(startedAt: on, accumulated: 0, powerOnAt: on)
    }
}

/// "1:05:09" or "5:09"
func formatClock(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    let h = total / 3600, m = total / 60 % 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

import AVFoundation
import ARKit
import AVKit
import CoreMotion
import ImageIO
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Vision

/// flange rating for names and lists: SANS 1123 tables ("1000/3", "1600/3") as they are, plain numbers as PN10, PN16
func pnText(_ v: String) -> String { v.isEmpty ? "" : (v.contains("/") ? v : "PN" + v) }

// Clarity Site: the pump station side of the app, per site (a "house" in the scan code).
//  • Job details: job number, site name, client.
//  • Walk-around video: film the site and say what is what; the spoken names become context
//    that the scan's note sheet offers as quick picks.
//  • Equipment register: pumps, motors, valves, flow meters, panels, gauges, pipe runs, with
//    automatic tags (P-01, M-01, V-01...), nameplate reading, photos and condition ratings.
//  • Levels: every level marked in the scans against the datum, in one list.
//  • PDF register (with photos, levels, condition summary and draft BoQ) and BoQ as CSV.
// Saved in <site folder>/site/site.json with photos in site/photos and videos in site/videos.

// MARK: - Model

enum EquipmentKind: String, Codable, CaseIterable, Identifiable {
  case pump, motor, valve, flowMeter, panel, gauge, pipe, fitting, tank, hoist, generator, kiosk, cableTray, civil
  var id: String { rawValue }
  var title: String {
    switch self {
    case .pump: return "Pump"
    case .motor: return "Motor"
    case .valve: return "Valve"
    case .flowMeter: return "Flow meter"
    case .panel: return "Panel / MCC"
    case .gauge: return "Pressure gauge"
    case .pipe: return "Pipe run"
    case .fitting: return "Fitting"
    case .tank: return "Tank"
    case .hoist: return "Hoist / crane beam"
    case .generator: return "Generator"
    case .kiosk: return "Kiosk / DB"
    case .cableTray: return "Cable tray"
    case .civil: return "Civil (plinth, sump, chamber)"
    }
  }
  var plural: String {
    switch self {
    case .pump: return "Pumps"
    case .motor: return "Motors"
    case .valve: return "Valves"
    case .flowMeter: return "Flow meters"
    case .panel: return "Panels / MCC"
    case .gauge: return "Pressure gauges"
    case .pipe: return "Pipe runs"
    case .fitting: return "Fittings"
    case .tank: return "Tanks"
    case .hoist: return "Hoists / crane beams"
    case .generator: return "Generators"
    case .kiosk: return "Kiosks / DBs"
    case .cableTray: return "Cable trays"
    case .civil: return "Civil"
    }
  }
  var prefix: String {
    switch self {
    case .pump: return "P"
    case .motor: return "M"
    case .valve: return "V"
    case .flowMeter: return "FM"
    case .panel: return "MCC"
    case .gauge: return "PG"
    case .pipe: return "L"
    case .fitting: return "F"
    case .tank: return "T"
    case .hoist: return "H"
    case .generator: return "G"
    case .kiosk: return "K"
    case .cableTray: return "CT"
    case .civil: return "C"
    }
  }
  var symbol: String {
    switch self {
    case .pump: return "fan"
    case .motor: return "bolt.circle"
    case .valve: return "circle.grid.cross"
    case .flowMeter: return "gauge.with.dots.needle.33percent"
    case .panel: return "rectangle.split.3x3"
    case .gauge: return "gauge"
    case .pipe: return "line.diagonal"
    case .fitting: return "arrow.triangle.branch"
    case .tank: return "cylinder"
    case .hoist: return "arrow.up.and.down.square"
    case .generator: return "bolt.fill"
    case .kiosk: return "door.left.hand.closed"
    case .cableTray: return "line.3.horizontal"
    case .civil: return "square.stack.3d.up"
    }
  }
  var fields: [String] {
    switch self {
    case .pump: return ["Make", "Model", "Serial", "Flow", "Head", "Power (kW)", "Speed (rpm)", "Suction DN", "Delivery DN", "Plinth (mm)"]
    case .motor: return ["Make", "Frame", "Power (kW)", "Speed (rpm)", "Voltage", "Current (A)"]
    case .valve: return ["Type", "Pipe OD (mm)", "DN", "PN", "Ends", "Make"]
    case .flowMeter: return ["Make", "Model", "DN", "Range"]
    case .panel: return ["Name", "Starters", "Meters", "Supply"]
    case .gauge: return ["Range", "Connection", "Location"]
    case .pipe: return ["DN", "Material", "Length (m)", "Fall", "From", "To"]
    case .fitting: return ["Type", "DN", "DN 2 (reducer, tee)", "Angle", "PN", "Material"]
    case .tank: return ["Type", "Diameter (mm)", "Height (mm)", "Volume (kL)", "Material", "Inlet DN", "Outlet DN"]
    case .hoist: return ["Type", "SWL (t)", "Beam height (mm)", "Span (mm)", "Make", "Load test date"]
    case .generator: return ["Make", "Model", "kVA", "Fuel", "Tank (L)", "ATS"]
    case .kiosk: return ["Name", "Supply", "Main breaker (A)", "Meter", "Size (mm)"]
    case .cableTray: return ["Width (mm)", "Height (mm)", "Length (m)", "Type", "Route"]
    case .civil: return ["Type", "Length (mm)", "Width (mm)", "Depth / height (mm)", "Cover"]
    }
  }
  /// one-tap choices for the Type field
  var typePicks: [String] {
    switch self {
    case .valve: return ["Gate", "Butterfly", "Non-return", "Air valve", "Ball", "Knife gate", "Pressure reducing", "Foot valve"]
    case .fitting: return ["Bend 90°", "Bend 45°", "Tee", "Reducer", "Flange adaptor", "Dismantling joint", "Blank flange", "Puddle pipe"]
    case .tank: return ["Reservoir", "Elevated", "Pressure vessel", "Chemical", "Diesel"]
    case .hoist: return ["Monorail", "Gantry", "Overhead crane", "Chain block", "Lifting eye"]
    case .cableTray: return ["Ladder", "Perforated", "Wire mesh", "Trunking"]
    case .civil: return ["Plinth", "Sump", "Valve chamber", "Wet well", "Manhole", "Cover slab", "Thrust block"]
    default: return []
    }
  }
}

enum ItemCondition: String, Codable, CaseIterable, Identifiable {
  case none, good, fair, poor
  var id: String { rawValue }
  var title: String {
    switch self {
    case .none: return "Not rated"
    case .good: return "Good"
    case .fair: return "Fair"
    case .poor: return "Poor"
    }
  }
  var color: Color {
    switch self {
    case .none: return .secondary
    case .good: return .green
    case .fair: return .orange
    case .poor: return .red
    }
  }
}

struct EquipmentItem: Codable, Identifiable, Equatable {
  var id: String
  var tag: String
  var kind: EquipmentKind
  var values: [String: String] = [:]
  var location: String = ""
  var condition: ItemCondition = .none
  var problem: String = ""
  var action: String = ""
  /// site/photos/<name>.jpg
  var photos: [String] = []
  var createdAt: Date = Date()
  /// site/equipment/<id>/model.usdz: close-up Object Capture model of this item (EquipmentCapture.swift)
  var model3D: String? = nil

  func value(_ key: String) -> String { (values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

  /// one-line summary for lists and the PDF
  var summary: String {
    var parts: [String] = []
    switch kind {
    case .pump:
      parts = [value("Make"), value("Model"), value("Flow"), value("Head"), value("Power (kW)").isEmpty ? "" : value("Power (kW)") + " kW"]
    case .motor:
      parts = [value("Make"), value("Power (kW)").isEmpty ? "" : value("Power (kW)") + " kW", value("Speed (rpm)").isEmpty ? "" : value("Speed (rpm)") + " rpm"]
    case .valve:
      parts = [value("DN").isEmpty ? "" : "DN" + value("DN"), pnText(value("PN")), value("Type")]
    case .flowMeter:
      parts = [value("DN").isEmpty ? "" : "DN" + value("DN"), value("Make"), value("Range")]
    case .panel:
      parts = [value("Name"), value("Starters").isEmpty ? "" : value("Starters") + " starters", value("Meters")]
    case .gauge:
      parts = [value("Range"), value("Location")]
    case .pipe:
      parts = [value("DN").isEmpty ? "" : "DN" + value("DN"), value("Material"), value("Length (m)").isEmpty ? "" : value("Length (m)") + " m"]
    case .fitting:
      parts = [value("Type"), value("DN").isEmpty ? "" : "DN" + value("DN") + (value("DN 2 (reducer, tee)").isEmpty ? "" : "×" + value("DN 2 (reducer, tee)")), pnText(value("PN"))]
    case .tank:
      parts = [value("Type"), value("Volume (kL)").isEmpty ? "" : value("Volume (kL)") + " kL", value("Diameter (mm)").isEmpty ? "" : "Ø" + value("Diameter (mm)")]
    case .hoist:
      parts = [value("Type"), value("SWL (t)").isEmpty ? "" : value("SWL (t)") + " t", value("Beam height (mm)").isEmpty ? "" : "beam " + value("Beam height (mm)")]
    case .generator:
      parts = [value("Make"), value("kVA").isEmpty ? "" : value("kVA") + " kVA", value("Fuel")]
    case .kiosk:
      parts = [value("Name"), value("Supply"), value("Main breaker (A)").isEmpty ? "" : value("Main breaker (A)") + " A"]
    case .cableTray:
      parts = [value("Type"), value("Width (mm)").isEmpty ? "" : value("Width (mm)") + " wide", value("Length (m)").isEmpty ? "" : value("Length (m)") + " m"]
    case .civil:
      parts = [value("Type"), [value("Length (mm)"), value("Width (mm)"), value("Depth / height (mm)")].filter { !$0.isEmpty }.joined(separator: "×")]
    }
    let s = parts.filter { !$0.isEmpty }.joined(separator: " · ")
    return s.isEmpty ? kind.title : s
  }
}

struct WalkVideo: Codable, Identifiable, Equatable {
  var id: String
  /// site/videos/<name>.mov
  var file: String
  var transcript: String = ""
  /// names picked out of what was said ("Suction pipe DN150", "Delivery main")
  var names: [String] = []
  var createdAt: Date = Date()
  /// what was said, line by line with the time into the video (seconds); nil for videos transcribed before build 15
  var lines: [WalkLine]? = nil
  /// site/videos/<id>.walk.json when the video was recorded with tracking (WalkTrack.swift)
  var track: String? = nil
}

struct WalkLine: Codable, Hashable {
  var t: Double
  var text: String
}

struct SiteFile: Codable {
  var format = "clarity-site/1"
  var jobNumber = ""
  var siteName = ""
  var client = ""
  var items: [EquipmentItem] = []
  var videos: [WalkVideo] = []
  /// tape sizes typed in the register for openings from the "to measure" list ("Window 2": "420 x 420")
  var openingSizes: [String: String]? = nil
  /// what the site datum (level 0) is, set by the first datum in any scan: "Datum 0: pump room floor"
  var datumName: String? = nil
  /// when the whole site was last copied to Files (Back up site)
  var lastBackup: Date? = nil
  /// checklist items marked "not on this site" (SiteChecklist ids)
  var checklistSkip: [String]? = nil
  /// what the tape said for scan readings (SiteLevel id → "620" or "420 x 420")
  var tapeReadings: [String: String]? = nil
  /// names from the walk video that were waved off in "Heard in the walk video" (OfficeExport.swift)
  var heardDismissed: [String]? = nil
  /// scanned paper sketches from site (SiteSketches.swift)
  var sketches: [SiteSketch]? = nil
  /// build 39 (SiteExtras.swift): GPS pins and access notes, readings, phone measurements, pipe runs
  var location: SiteLocation? = nil
  var readings: [ReadingSet]? = nil
  var phoneMeasures: [PhoneMeasure]? = nil
  var pipeRuns: [PipeRun]? = nil
}

// MARK: - Openings to measure (said in the walk-around video)

struct ToMeasure: Identifiable, Hashable {
  var id: String { label }
  /// "Window 2"
  let label: String
  /// what was said around it
  let hint: String
}

struct MeasuredOpening: Identifiable {
  let id: String
  let tag: String?
  let text: String
  let width: Float?
  let height: Float?
  let sill: Float?
  let room: String
}

enum OpeningChecklist {
  /// words in the walk-around transcript that mean "there is an opening to measure here"
  static let words: [(pattern: String, label: String)] = [
    ("windows?", "Window"), ("doors?", "Door"), ("openings?", "Opening"), ("holes?", "Opening"),
    ("vents?", "Vent"), ("louv(re|er)s?", "Vent"), ("hatch(es)?", "Hatch"), ("manholes?", "Hatch"),
    ("sleeves?", "Sleeve"), ("penetrations?", "Sleeve"), ("cut-?outs?", "Opening"),
  ]

  /// every opening mentioned, numbered per kind in the order said: Window 1, Window 2, Door 1…
  static func mentions(_ houseURL: URL) -> [ToMeasure] {
    let videos = SiteIO.load(houseURL).videos.sorted { $0.createdAt < $1.createdAt }
    var counts: [String: Int] = [:]
    var out: [ToMeasure] = []
    for v in videos {
      let sentences = v.transcript.components(separatedBy: CharacterSet(charactersIn: ".?!\n"))
      for s in sentences {
        let lower = s.lowercased()
        var hits: [(Range<String.Index>, String)] = []
        for w in words {
          guard let re = try? NSRegularExpression(pattern: "\\b" + w.pattern + "\\b") else { continue }
          for m in re.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)) {
            if let r = Range(m.range, in: lower) { hits.append((r, w.label)) }
          }
        }
        for (_, label) in hits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
          counts[label, default: 0] += 1
          let hint = s.trimmingCharacters(in: .whitespacesAndNewlines)
          out.append(ToMeasure(label: "\(label) \(counts[label]!)", hint: String(hint.prefix(90))))
        }
      }
    }
    return out
  }

  /// opening notes from every scan of the site (plus the scan running now)
  static func measured(house: HouseProject, current: ScanBundle?) -> [MeasuredOpening] {
    var seen = Set<String>()
    var out: [MeasuredOpening] = []
    var bundles = house.sessions.map { house.bundle(for: $0) }
    if let current { bundles.append(current) }
    for b in bundles {
      for n in FieldNotesFile.load(b) where n.kind == .opening && !seen.contains(n.id) {
        seen.insert(n.id)
        out.append(MeasuredOpening(id: n.id, tag: n.tag, text: n.text, width: n.openW, height: n.openH, sill: n.sill, room: n.roomName))
      }
    }
    return out
  }

  static func remaining(house: HouseProject, current: ScanBundle?) -> [ToMeasure] {
    let done = Set(measured(house: house, current: current).compactMap { $0.tag?.lowercased() })
    let typed = SiteIO.load(house.url).openingSizes ?? [:]
    return mentions(house.url).filter { m in
      !done.contains(m.label.lowercased()) && (typed[m.label] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }
  }

  /// which list item a saved note names: the one written first ("Window 2: Opening 420 × 420 mm")
  static func tag(in text: String, from items: [ToMeasure]) -> String? {
    var best: (String.Index, String)?
    for i in items {
      let pattern = NSRegularExpression.escapedPattern(for: i.label) + "(?![0-9])"
      if let r = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
        if best == nil || r.lowerBound < best!.0 { best = (r.lowerBound, i.label) }
      }
    }
    return best?.1
  }
}

struct ToMeasureSheet: View {
  let items: [ToMeasure]
  let onClose: () -> Void
  var body: some View {
    NavigationStack {
      List {
        Section {
          ForEach(items) { i in
            VStack(alignment: .leading, spacing: 3) {
              Text(i.label).font(.headline)
              Text("\u{201C}\(i.hint)\u{201D}").font(.caption).foregroundStyle(.secondary)
            }
          }
        } footer: {
          Text("Tap Opening, aim at one corner of the opening and tap, then the opposite corner and tap. Pick which one it is before saving. Or type the tape size in the Site register.")
        }
      }
      .clarityScreen()
      .navigationTitle("Still to measure")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) } }
    }
  }
}

enum SiteIO {
  static func folder(_ houseURL: URL) -> URL { houseURL.appendingPathComponent("site", isDirectory: true) }
  static func file(_ houseURL: URL) -> URL { folder(houseURL).appendingPathComponent("site.json") }

  static func load(_ houseURL: URL) -> SiteFile {
    guard let data = try? Data(contentsOf: file(houseURL)) else { return SiteFile() }
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return (try? d.decode(SiteFile.self, from: data)) ?? SiteFile()
  }

  static func save(_ site: SiteFile, _ houseURL: URL) throws {
    try FileManager.default.createDirectory(at: folder(houseURL), withIntermediateDirectories: true)
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    e.dateEncodingStrategy = .iso8601
    try e.encode(site).write(to: file(houseURL), options: .atomic)
  }

  /// names from the walk-around videos, for the scan's note sheet
  static func contextNames(_ houseURL: URL) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for v in load(houseURL).videos {
      for n in v.names where !n.isEmpty && !seen.contains(n.lowercased()) {
        seen.insert(n.lowercased())
        out.append(n)
      }
    }
    return out
  }

  /// only our own relative paths: site files can come from imported folders
  static func isSafe(_ path: String) -> Bool {
    (path.hasPrefix("photos/") || path.hasPrefix("videos/") || path.hasPrefix("equipment/")) && !path.contains("..") && !path.contains("\\")
  }

  static func newID() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    return f.string(from: Date()) + "-" + String(UUID().uuidString.prefix(4))
  }
}

// MARK: - Store

@MainActor
final class SiteStore: ObservableObject {
  let houseURL: URL
  @Published var site: SiteFile
  @Published var error: String?

  init(houseURL: URL, fallbackName: String) {
    self.houseURL = houseURL
    var s = SiteIO.load(houseURL)
    if s.siteName.isEmpty { s.siteName = fallbackName }
    site = s
  }

  var folder: URL { SiteIO.folder(houseURL) }

  /// One store per site, shared by every screen that has it open, so one screen can't save an older
  /// copy over what another just added (hand drawings, readings, measurements). Build 40 fix.
  private final class WeakRef { weak var store: SiteStore?; init(_ s: SiteStore) { store = s } }
  private static var liveStores: [String: WeakRef] = [:]
  static func shared(houseURL: URL, fallbackName: String) -> SiteStore {
    let key = houseURL.standardizedFileURL.path
    if let s = liveStores[key]?.store { return s }
    let s = SiteStore(houseURL: houseURL, fallbackName: fallbackName)
    liveStores = liveStores.filter { $0.value.store != nil }
    liveStores[key] = WeakRef(s)
    return s
  }

  /// re-read the site file (another screen may have added hand drawings since this one opened)
  func reload() {
    var s = SiteIO.load(houseURL)
    if s.siteName.isEmpty { s.siteName = site.siteName }
    site = s
  }

  func save() {
    do { try SiteIO.save(site, houseURL) } catch { self.error = "Couldn't save: \(error.localizedDescription)" }
  }

  func items(_ kind: EquipmentKind) -> [EquipmentItem] { site.items.filter { $0.kind == kind }.sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending } }

  func nextTag(_ kind: EquipmentKind) -> String {
    let used = site.items.filter { $0.kind == kind }.compactMap { Int($0.tag.split(separator: "-").last ?? "") }
    return String(format: "%@-%02d", kind.prefix, (used.max() ?? 0) + 1)
  }

  func upsert(_ item: EquipmentItem) {
    if let i = site.items.firstIndex(where: { $0.id == item.id }) { site.items[i] = item } else { site.items.append(item) }
    save()
  }

  func delete(_ item: EquipmentItem) {
    for p in item.photos where SiteIO.isSafe(p) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(p)) }
    try? FileManager.default.removeItem(at: EquipmentModels.folder(site: folder, itemID: item.id))
    site.items.removeAll { $0.id == item.id }
    save()
  }

  func savePhoto(_ image: UIImage) -> String? {
    let name = "photos/\(SiteIO.newID()).jpg"
    let url = folder.appendingPathComponent(name)
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard let data = image.resized(maxEdge: 2000).jpegData(compressionQuality: 0.82) else { return nil }
      try data.write(to: url, options: .atomic)
      return name
    } catch {
      self.error = "Photo not saved: \(error.localizedDescription)"
      return nil
    }
  }

  func image(_ path: String) -> UIImage? {
    guard SiteIO.isSafe(path) else { return nil }
    return UIImage(contentsOfFile: folder.appendingPathComponent(path).path)
  }

  func upsert(_ video: WalkVideo) {
    if let i = site.videos.firstIndex(where: { $0.id == video.id }) { site.videos[i] = video } else { site.videos.append(video) }
    save()
  }

  func delete(_ video: WalkVideo) {
    if SiteIO.isSafe(video.file) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(video.file)) }
    if let t = video.track, SiteIO.isSafe(t) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(t)) }
    site.videos.removeAll { $0.id == video.id }
    save()
  }

  /// copy a recorded video into the site folder
  func importVideo(_ source: URL) -> String? {
    let name = "videos/\(SiteIO.newID()).\(source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased())"
    let url = folder.appendingPathComponent(name)
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: source, to: url)
      return name
    } catch {
      self.error = "Video not saved: \(error.localizedDescription)"
      return nil
    }
  }
}

// MARK: - Levels (from the scan notes)

struct SiteLevel: Identifiable {
  var id: String
  var text: String
  var millimetres: Float
  var datum: Bool
  var room: String
  var session: String
  /// what the list shows on the right: "+1300 mm", "Datum 0", "620 mm", "1.2°"
  var display: String
  /// scan values a tape can check (mm): tape [distance], opening [width, height], pipe [OD]
  var scan: [Float] = []
}

enum SiteLevels {
  static func all(_ house: HouseProject) -> [SiteLevel] {
    var out: [SiteLevel] = []
    for s in house.sessions.sorted(by: { $0.startedAt < $1.startedAt }) {
      for n in FieldNotesFile.load(house.bundle(for: s)) where n.kind == .level || n.kind == .tape || n.kind == .slope || n.kind == .opening || n.kind == .pipe {
        let display: String
        switch n.kind {
        case .opening:
          display = (n.openW != nil && n.openH != nil) ? String(format: "%.0f \u{00D7} %.0f", n.openW!, n.openH!) : String(format: "%.0f mm diag", n.distance ?? 0)
        case .tape: display = String(format: "%.0f mm", n.distance ?? 0)
        case .slope: display = String(format: "%.1f\u{00B0}", n.slope ?? 0)
        case .pipe: display = String(format: "OD %.0f", n.pipeOD ?? 0) + (n.pipeDN.map { " DN\($0)" } ?? "")
        default: display = (n.datum ?? false) ? ((n.level ?? 0) == 0 ? "Datum 0" : "Datum " + format(n.level ?? 0)) : format(n.level ?? 0) + " mm"
        }
        var scan: [Float] = []
        switch n.kind {
        case .tape: scan = n.distance.map { [$0] } ?? []
        case .opening: if let w = n.openW, let h = n.openH { scan = [w, h] }
        case .pipe: scan = n.pipeOD.map { [$0] } ?? []
        default: break
        }
        out.append(SiteLevel(id: s.id + n.id, text: n.text, millimetres: n.level ?? 0, datum: n.datum ?? false,
                             room: n.roomName, session: s.startedAt.formatted(date: .abbreviated, time: .shortened), display: display, scan: scan))
      }
    }
    return out
  }

  static func format(_ mm: Float) -> String {
    let v = Int(mm.rounded())
    return v == 0 ? "0" : (v > 0 ? "+\(v)" : "\u{2212}\(-v)")
  }
}

// MARK: - Pipe size from outside diameter

enum PipeSizes {
  /// DN and the outside diameters it can have (steel, PVC/HDPE, ductile iron), mm
  static let table: [(dn: Int, od: [Double])] = [
    (25, [33.7, 32]), (32, [42.4, 40]), (40, [48.3, 50]), (50, [60.3, 63, 66]), (65, [76.1, 75, 82]),
    (80, [88.9, 90, 98]), (100, [114.3, 110, 118]), (125, [139.7, 125, 144]), (150, [168.3, 160, 170]),
    (200, [219.1, 200, 225, 222]), (250, [273.0, 250, 274]), (300, [323.9, 315, 326]),
    (350, [355.6, 355, 378]), (400, [406.4, 400, 429]), (450, [457.0, 450, 480]), (500, [508.0, 500, 532]),
  ]

  /// nearest DN for a measured OD, if it is within 6 %
  static func suggest(od: Double) -> (dn: Int, matched: Double)? {
    var best: (Int, Double, Double)?
    for row in table { for o in row.od {
      let err = abs(o - od) / o
      if best == nil || err < best!.2 { best = (row.dn, o, err) }
    } }
    guard let b = best, b.2 <= 0.06 else { return nil }
    return (b.0, b.1)
  }
}

// MARK: - Nameplate reading

enum Nameplate {
  static func read(_ image: UIImage) async -> [String] {
    guard let cg = image.cgImage else { return [] }
    let orientation = CGImagePropertyOrientation(image.imageOrientation)
    return await Task.detached(priority: .userInitiated) {
      let req = VNRecognizeTextRequest()
      req.recognitionLevel = .accurate
      req.usesLanguageCorrection = false
      let handler = VNImageRequestHandler(cgImage: cg, orientation: orientation, options: [:])
      try? handler.perform([req])
      let found = (req.results ?? []).filter { ($0.topCandidates(1).first?.confidence ?? 0) > 0.3 }
        .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
      return found.compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }.value
  }

  /// map recognised lines onto the item's fields (only fields that are still empty are filled)
  static func map(_ lines: [String], kind: EquipmentKind) -> [String: String] {
    let all = lines.joined(separator: "\n")
    var out: [String: String] = [:]
    func first(_ pattern: String, _ group: Int = 1) -> String? {
      guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
      let ns = all as NSString
      guard let m = re.firstMatch(in: all, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > group,
            m.range(at: group).location != NSNotFound else { return nil }
      return ns.substring(with: m.range(at: group)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let num = "(\\d+(?:[.,]\\d+)?)"
    if let v = first(num + "\\s*kW\\b") { out["Power (kW)"] = v }
    if let v = first("(\\d{3,4})\\s*(?:rpm|r/min|min-1|1/min|min⁻¹)") { out["Speed (rpm)"] = v }
    if let v = first(num + "\\s*(l/s|lps|m3/h|m³/h|m3/hr)", 0) { out["Flow"] = v }
    if let v = first("(?:head|H)\\s*[:=]?\\s*" + num + "\\s*m\\b") { out["Head"] = v + " m" }
    if let v = first("(?:model|type)\\s*[:.]?\\s*([A-Z0-9][A-Z0-9 ./-]{1,24})") { out["Model"] = v }
    if let v = first("(?:serial|s/n|ser\\.?\\s*no\\.?)\\s*[:.]?\\s*([A-Z0-9][A-Z0-9./-]{2,24})") { out["Serial"] = v }
    if let v = first("(\\d{3})\\s*V\\b") { out["Voltage"] = v + " V" }
    if let v = first(num + "\\s*A\\b") { out["Current (A)"] = v }
    if let v = first("\\bDN\\s*(\\d{2,4})\\b") { out["DN"] = v }
    if let v = first("\\bPN\\s*(\\d{1,2})\\b") { out["PN"] = v }
    if let v = first("\\bframe\\s*[:.]?\\s*([0-9]{2,3}[A-Z]{0,2})") { out["Frame"] = v }
    // the make is usually the top line in capitals without numbers
    if let make = lines.first(where: { l in l.count >= 3 && l == l.uppercased() && l.rangeOfCharacter(from: .decimalDigits) == nil && l.rangeOfCharacter(from: .letters) != nil }) {
      out["Make"] = make.capitalized
    }
    let allowed = Set(kind.fields)
    return out.filter { allowed.contains($0.key) }
  }
}

extension CGImagePropertyOrientation {
  init(_ o: UIImage.Orientation) {
    switch o {
    case .up: self = .up
    case .down: self = .down
    case .left: self = .left
    case .right: self = .right
    case .upMirrored: self = .upMirrored
    case .downMirrored: self = .downMirrored
    case .leftMirrored: self = .leftMirrored
    case .rightMirrored: self = .rightMirrored
    @unknown default: self = .up
    }
  }
}

extension UIImage {
  func resized(maxEdge: CGFloat) -> UIImage {
    let m = max(size.width, size.height)
    guard m > maxEdge else { return self }
    let s = maxEdge / m
    let target = CGSize(width: (size.width * s).rounded(), height: (size.height * s).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in draw(in: CGRect(origin: .zero, size: target)) }
  }
}

// MARK: - Walk-around video transcription

enum WalkTranscriber {
  static func transcribe(_ video: URL) async throws -> (String, [WalkLine]) {
    let status = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
      SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
    }
    guard status == .authorized else { throw SiteError("Speech recognition is off. Allow it in Settings › Clarity Site.") }
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-ZA")) ?? SFSpeechRecognizer(), recognizer.isAvailable else {
      throw SiteError("Speech recognition isn't available right now.")
    }
    let audio = try await extractAudio(video)
    defer { try? FileManager.default.removeItem(at: audio) }
    let request = SFSpeechURLRecognitionRequest(url: audio)
    request.shouldReportPartialResults = false
    if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
    request.addsPunctuation = true
    let box = TaskBox()
    return try await withCheckedThrowingContinuation { c in
      var done = false
      box.task = recognizer.recognitionTask(with: request) { result, error in
        if done { return }
        if let error {
          done = true
          box.task = nil
          c.resume(throwing: error)
        } else if let result, result.isFinal {
          done = true
          box.task = nil
          c.resume(returning: (result.bestTranscription.formattedString, lines(result.bestTranscription.segments)))
        }
      }
    }
  }

  /// group the recognised words into short lines: a new line after a pause, a full stop or 14 words
  static func lines(_ segments: [SFTranscriptionSegment]) -> [WalkLine] {
    var out: [WalkLine] = []
    var words: [String] = []
    var start = 0.0, lastEnd = 0.0
    for s in segments {
      if !words.isEmpty && (s.timestamp - lastEnd > 1.2 || words.count >= 14) {
        out.append(WalkLine(t: start, text: words.joined(separator: " ")))
        words = []
      }
      if words.isEmpty { start = s.timestamp }
      words.append(s.substring)
      lastEnd = s.timestamp + s.duration
      if let c = s.substring.last, ".?!".contains(c) {
        out.append(WalkLine(t: start, text: words.joined(separator: " ")))
        words = []
      }
    }
    if !words.isEmpty { out.append(WalkLine(t: start, text: words.joined(separator: " "))) }
    return out
  }

  private static func extractAudio(_ video: URL) async throws -> URL {
    let asset = AVURLAsset(url: video)
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("walk-\(UUID().uuidString).m4a")
    guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
      throw SiteError("The video's sound couldn't be read.")
    }
    export.outputURL = out
    export.outputFileType = .m4a
    await export.export()
    guard export.status == .completed else { throw SiteError(export.error?.localizedDescription ?? "The video's sound couldn't be read.") }
    return out
  }

  /// pick out "that is the suction pipe, DN150" style phrases
  static func names(from transcript: String) -> [String] {
    let markers = ["that is the ", "that's the ", "this is the ", "this is our ", "here is the ", "here's the ", "that is our ", "these are the ", "those are the "]
    var starts: [Range<String.Index>] = []
    for m in markers {
      var from = transcript.startIndex
      while let r = transcript.range(of: m, options: .caseInsensitive, range: from..<transcript.endIndex) {
        starts.append(r)
        from = r.upperBound
      }
    }
    starts.sort { $0.lowerBound < $1.lowerBound }
    var names: [String] = []
    for (i, r) in starts.enumerated() {
      let end = i + 1 < starts.count ? starts[i + 1].lowerBound : transcript.endIndex
      guard r.upperBound <= end else { continue }
      var phrase = String(transcript[r.upperBound..<end])
      if let cut = phrase.firstIndex(where: { ".?!".contains($0) }) { phrase = String(phrase[..<cut]) }
      phrase = phrase.replacingOccurrences(of: "(?i)[ ,]+(and|then|so|okay|ok)$", with: "", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-"))
      phrase = phrase.replacingOccurrences(of: "(?i)\\bd\\s*n\\s*(\\d)", with: "DN$1", options: .regularExpression)
      guard phrase.count >= 3, phrase.count <= 60 else { continue }
      names.append(phrase.prefix(1).uppercased() + phrase.dropFirst())
    }
    return names
  }
}

/// keeps the recognition task alive until it finishes
final class TaskBox { var task: SFSpeechRecognitionTask? }

struct SiteError: LocalizedError {
  let message: String
  init(_ m: String) { message = m }
  var errorDescription: String? { message }
}

// MARK: - Camera picker (photo or video)

struct CameraPicker: UIViewControllerRepresentable {
  enum Mode { case photo, video }
  let mode: Mode
  let onPhoto: (UIImage) -> Void
  let onVideo: (URL) -> Void
  let onDone: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeUIViewController(context: Context) -> UIImagePickerController {
    let p = UIImagePickerController()
    p.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
    if mode == .video {
      p.mediaTypes = [UTType.movie.identifier]
      if p.sourceType == .camera {
        p.cameraCaptureMode = .video
        p.videoQuality = .typeMedium
        p.videoMaximumDuration = 600
      }
    } else {
      p.mediaTypes = [UTType.image.identifier]
    }
    p.delegate = context.coordinator
    return p
  }

  func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

  final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    let parent: CameraPicker
    init(_ p: CameraPicker) { parent = p }
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
      if let url = info[.mediaURL] as? URL { parent.onVideo(url) }
      else if let image = info[.originalImage] as? UIImage { parent.onPhoto(image) }
      parent.onDone()
    }
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onDone() }
  }
}

// MARK: - Hub (entry from the site screen)

struct SiteHubLink: View {
  let house: HouseProject
  var body: some View {
    NavigationLink {
      SiteHubScreen(house: house)
    } label: {
      HStack(spacing: 14) {
        Image(systemName: "list.clipboard").font(.title2).foregroundStyle(Fieldwork.orange).frame(width: 36)
        VStack(alignment: .leading, spacing: 4) {
          Text("Site register").font(.headline).foregroundStyle(Fieldwork.ink)
          Text("Job details, walk-around video, equipment, levels, PDF").font(.footnote).foregroundStyle(Fieldwork.secondary)
        }
        Spacer()
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Fieldwork.secondary)
      }.padding(.vertical, 18).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

struct SiteShare: Identifiable {
  let id = UUID()
  let url: URL
}

/// which part of the site register a screen shows: the whole register, or one tab of the site screen
enum SiteHubPart {
  case all, equipment, measure, video, report
  var title: String {
    switch self {
    case .all: return "Site register"
    case .equipment: return "Equipment"
    case .measure: return "Measure"
    case .video: return "Video & plan"
    case .report: return "Report"
    }
  }
}

/// small photo thumbnail for the equipment list, read and shrunk off the main thread
enum ItemThumbLoader {
  static func load(_ url: URL) -> UIImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 144,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
    return UIImage(cgImage: cg)
  }
}

struct ItemThumb: View {
  let url: URL?
  let symbol: String
  @State private var image: UIImage?
  var body: some View {
    ZStack {
      if let image {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        Fieldwork.rule.opacity(0.6)
        Image(systemName: symbol).font(.title3).foregroundStyle(Fieldwork.secondary)
      }
    }
    .frame(width: 48, height: 48)
    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    .accessibilityHidden(true)
    .task(id: url) {
      guard let url else { image = nil; return }
      image = await Task.detached(priority: .utility) { ItemThumbLoader.load(url) }.value
    }
  }
}

struct SiteHubScreen: View {
  let house: HouseProject
  var part: SiteHubPart = .all
  @StateObject private var store: SiteStore
  @State private var query = ""
  @State private var filterKind: EquipmentKind?
  @State private var onlyMissing = false
  @State private var adding: EquipmentKind?
  @State private var editing: EquipmentItem?
  @State private var share: SiteShare?
  @State private var busy = false
  @State private var levels: [SiteLevel] = []
  @State private var mentions: [ToMeasure] = []
  @State private var measured: [MeasuredOpening] = []
  @State private var scanningObject = false
  /// build 43: "Still needed" count, worked out once when the tab opens (not on every redraw)
  @State private var stillOpen = 0
  @State private var appearTick = 0
  @State private var busyText = "Making the PDF…"
  @State private var pickingOffice = false
  @State private var officeName = OfficeTarget.name
  @State private var msUser = MSAccount.user
  @State private var msSignedIn = MSAccount.signedIn
  @State private var pickingCloud = false
  @State private var officeDone: OfficeSender.Result?
  @ObservedObject private var queue = OfficeQueue.shared
  @State private var pickingJob = false

  init(house: HouseProject, part: SiteHubPart = .all) {
    self.house = house
    self.part = part
    _store = StateObject(wrappedValue: SiteStore.shared(houseURL: house.url, fallbackName: house.name))
  }

  private func shows(_ parts: SiteHubPart...) -> Bool { part == .all || parts.contains(part) }

  var body: some View {
    List {
      if part == .all {
      Section {
        Button { scanningObject = true } label: {
          Label("Scan object in detail (pump, valve set)", systemImage: "cube.transparent").font(.headline)
        }
      }
      }
      if shows(.report) {
      Section {
        NavigationLink {
          SiteChecklistScreen(house: house, store: store)
        } label: {
          let c = SiteChecklist.make(house: house, site: store.site)
          Label {
            VStack(alignment: .leading, spacing: 2) {
              Text("Before you leave").font(.headline)
              Text("\(c.filter { $0.done }.count) of \(c.count) done" + (c.contains { !$0.done } ? " · " + (c.first { !$0.done }?.title ?? "") : " · all done"))
                .font(.caption).foregroundStyle(c.allSatisfy { $0.done } ? Color.green : Color.orange).lineLimit(1)
            }
          } icon: { Image(systemName: c.allSatisfy { $0.done } ? "checkmark.seal.fill" : "checklist").foregroundStyle(c.allSatisfy { $0.done } ? Color.green : Color.orange) }
        }
        NavigationLink {
          StillNeededScreen(house: house, store: store)
        } label: {
          let n = stillOpen
          Label {
            VStack(alignment: .leading, spacing: 2) {
              Text("Still needed").font(.headline)
              Text(n == 0 ? "Nothing open · labels and tape done" : "\(n) open · tape, labels, depths, unlabelled things")
                .font(.caption).foregroundStyle(n == 0 ? Color.green : Color.orange)
            }
          } icon: { Image(systemName: n == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle").foregroundStyle(n == 0 ? Color.green : Color.orange) }
        }
      }
      Section("Job") {
        TextField("Job number (e.g. J2513)", text: $store.site.jobNumber).textInputAutocapitalization(.characters)
        TextField("Site name", text: $store.site.siteName)
        TextField("Client", text: $store.site.client)
      }
      SiteLocationSection(store: store)
      }
      if shows(.video) {
      Section {
        NavigationLink {
          WalkVideosScreen(store: store)
        } label: {
          Label {
            VStack(alignment: .leading, spacing: 2) {
              Text("Walk-around video")
              Text(store.site.videos.isEmpty ? "Film the site first and say what is what" : "\(store.site.videos.count) video\(store.site.videos.count == 1 ? "" : "s") · \(SiteIO.contextNames(house.url).count) names for the scan")
                .font(.caption).foregroundStyle(.secondary)
            }
          } icon: { Image(systemName: "video.badge.waveform") }
        }
        NavigationLink {
          SitePlanScreen(store: store)
        } label: {
          Label {
            VStack(alignment: .leading, spacing: 2) {
              Text("Site plan")
              Text(store.site.videos.contains { $0.track != nil } ? "From the tracked walk · PDF and DXF" : "Record a walk video with tracking first")
                .font(.caption).foregroundStyle(.secondary)
            }
          } icon: { Image(systemName: "map") }
        }
      } footer: { Text("Names you say in the video show up as quick picks when you add notes during the scan.") }
      }

      if part == .equipment || part == .all { ReadingsSection(store: store) }
      if part == .equipment { equipmentSections }

      if part == .all {
      Section {
        Menu {
          ForEach(EquipmentKind.allCases) { k in
            Button { adding = k } label: { Label(k.title, systemImage: k.symbol) }
          }
        } label: { Label("Add equipment", systemImage: "plus.circle.fill").font(.headline) }
      }

      ForEach(EquipmentKind.allCases) { kind in
        let list = store.items(kind)
        if !list.isEmpty {
          Section(kind.plural) {
            ForEach(list) { item in
              Button { editing = item } label: { row(item) }.buttonStyle(.plain)
                .swipeActions { Button("Delete", role: .destructive) { store.delete(item) } }
            }
          }
        }
      }
      }

      if shows(.measure) {
      PhoneMeasureSection(store: store)
      SketchesSection(store: store)
      if !mentions.isEmpty {
        Section {
          ForEach(mentions) { m in
            let hit = measured.first { $0.tag?.lowercased() == m.label.lowercased() }
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Image(systemName: hit != nil || !(store.site.openingSizes?[m.label] ?? "").isEmpty ? "checkmark.circle.fill" : "circle")
                  .foregroundStyle(hit != nil || !(store.site.openingSizes?[m.label] ?? "").isEmpty ? Color.green : Color.orange)
                Text(m.label).font(.subheadline.weight(.semibold))
                Spacer()
                if let h = hit, let w = h.width, let ht = h.height {
                  Text(String(format: "%.0f \u{00D7} %.0f", w, ht)).font(.subheadline.monospacedDigit().weight(.semibold))
                }
              }
              Text("\u{201C}\(m.hint)\u{201D}").font(.caption2).foregroundStyle(.secondary)
              if hit == nil {
                TextField("Tape size, e.g. 420 x 420", text: Binding(
                  get: { store.site.openingSizes?[m.label] ?? "" },
                  set: { v in var d = store.site.openingSizes ?? [:]; d[m.label] = v; store.site.openingSizes = d; store.save() }))
                  .font(.footnote).textFieldStyle(.roundedBorder)
              }
            }
          }
        } header: { Text("Openings to measure") } footer: {
          Text("From what you said in the walk-around video. Measure each one in a scan with Opening (tap two opposite corners), or type the tape size here.")
        }
      }

      Section {
        NavigationLink { TapeCheckScreen(house: house, store: store) } label: { Label("Tape vs scan check", systemImage: "ruler") }
        NavigationLink { PipeListScreen(house: house) } label: { Label("Pipe list (L1, L2… as tagged in 3D)", systemImage: "line.diagonal") }
      }
      Section("Levels, tapes and slopes from the scans") {
        if let d = store.site.datumName, !d.isEmpty {
          Label("Site datum: " + d, systemImage: "ruler").font(.footnote.weight(.semibold))
        }
        if levels.isEmpty {
          Text("In the scan: tap Level on the floor to set the datum, then on pipe bottoms or the wet well floor. Tape measures point to point. Slope reads a pipe's fall with the phone laid on it.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(levels) { l in
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(l.text).font(.subheadline)
              Text("\(l.room) · \(l.session)").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Text(l.display).font(.subheadline.monospacedDigit().weight(.semibold))
          }
        }
      }
      }

      if shows(.report) {
      Section {
        Button { sendToOffice() } label: {
          Label {
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                Text("Send to office").font(.headline)
                let open = stillOpen
                if open > 0 {
                  Text("\(open) still needed").font(.caption2.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Color.orange, in: Capsule())
                }
              }
              Text(store.site.jobNumber.isEmpty ? "Pick the job below first" : "Register, BoQ, photos, sketches, scans and Job Manager file into the job's 07 SITE folder")
                .font(.caption).foregroundStyle(Fieldwork.secondary)
            }
          } icon: { Image(systemName: "paperplane.fill") }
        }.disabled(store.site.jobNumber.trimmingCharacters(in: .whitespaces).isEmpty)
        officeStatus
        Button { if OfficeTarget.isSet { pickingJob = true } else if MSAccount.signedIn { pickingCloud = true } else { pickingOffice = true } } label: {
          Label {
            VStack(alignment: .leading, spacing: 2) {
              Text(store.site.jobNumber.isEmpty ? "Pick the job on OneDrive" : "Job: " + store.site.jobNumber + (store.site.siteName.isEmpty ? "" : " – " + store.site.siteName))
                .font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink).lineLimit(1)
              Text("Choose an existing job folder, or make a new one (2027 folders)").font(.caption).foregroundStyle(Fieldwork.secondary)
            }
          } icon: { Image(systemName: "folder.badge.gearshape") }
        }
        if msSignedIn {
          HStack {
            Label(OneDriveRoot.ref.map { "OneDrive: " + $0.path } ?? "OneDrive: pick the jobs folder", systemImage: "cloud.fill")
              .font(.footnote).foregroundStyle(Fieldwork.secondary).lineLimit(2)
            Spacer()
            Button(OneDriveRoot.ref == nil ? "Pick" : "Change") { pickingCloud = true }.font(.footnote.weight(.semibold))
          }
          HStack {
            Text(msUser ?? "Signed in with Microsoft").font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(1)
            Spacer()
            Button("Sign out", role: .destructive) { MSAccount.signOut(); msSignedIn = false; msUser = nil; officeName = OfficeTarget.name }.font(.caption.weight(.semibold))
          }
        } else {
          Button { signInMicrosoft() } label: {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text("Sign in with Microsoft").font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
                Text("Send straight to the company OneDrive (your Clarity email)").font(.caption).foregroundStyle(Fieldwork.secondary)
              }
            } icon: { Image(systemName: "person.badge.key.fill") }
          }
          HStack {
            Label("Files folder: " + officeName, systemImage: "folder").font(.footnote).foregroundStyle(Fieldwork.secondary).lineLimit(1)
            Spacer()
            Button(OfficeFolder.isSet ? "Change" : "Pick") { pickingOffice = true }.font(.footnote.weight(.semibold))
          }
        }
      } header: { Text("Office") } footer: {
        Text("Sign in with your Clarity Microsoft account once and pick the OneDrive folder that holds the job folders (e.g. 1-CLARITY › 1 - JOBS 2027). The app finds the folder starting with the job number and fills 07 SITE (register, BoQ), 01 SITE PACK, 02 PHOTOS, 04 SCANS and 05 SKETCHES. It never overwrites a file. Register, photos and sketches go on any signal; the big scan zip waits for WiFi. No signal? Tap Send anyway: it all goes on its own later while the app is open.")
      }
      Section {
        Button { exportPDF() } label: { Label("Export PDF register", systemImage: "doc.richtext") }
        Button { exportBoQ() } label: { Label("Draft BoQ (CSV for the quote)", systemImage: "tablecells") }
        Button { exportJobManager() } label: { Label("Job Manager file (quote, fix and drawing tasks)", systemImage: "list.bullet.clipboard") }
      } footer: {
        Text("The PDF has the register with photos, levels, condition summary and a draft bill of quantities. Prices are added at the office from the supplier list.")
      }
      }
    }
    .scrollContentBackground(.hidden)
    .background(Fieldwork.paper)
    .tint(Fieldwork.blue)
    .toolbar {
      if part == .equipment {
        ToolbarItem(placement: .topBarTrailing) {
          Menu {
            ForEach(EquipmentKind.allCases) { k in
              Button { adding = k } label: { Label(k.title, systemImage: k.symbol) }
            }
          } label: { Label("Add", systemImage: "plus").labelStyle(.titleAndIcon).font(.body.weight(.semibold)) }
            .accessibilityLabel("Add equipment")
        }
      }
    }
    .navigationTitle(part != .all ? part.title : (store.site.jobNumber.isEmpty ? "Site register" : store.site.jobNumber))
    .sheet(isPresented: $scanningObject, onDismiss: { store.site = SiteIO.load(store.houseURL) }) { ScanObjectScreen(house: house) }
    .navigationBarTitleDisplayMode(.inline)
    .onChange(of: store.site.jobNumber) { _, _ in store.save() }
    .onChange(of: store.site.siteName) { _, _ in store.save() }
    .onChange(of: store.site.client) { _, _ in store.save() }
    .task(id: "\(store.site.items.count)-\(appearTick)") {
      let h = house, site = store.site
      stillOpen = await Task.detached(priority: .utility) { StillNeeded.openCount(house: h, site: site) }.value
    }
    .onAppear {
      appearTick += 1
      if shows(.measure, .report) {
        levels = SiteLevels.all(house)
        mentions = OpeningChecklist.mentions(house.url)
        measured = OpeningChecklist.measured(house: house, current: nil)
      }
    }
    .overlay { if busy { ProgressView(busyText).padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
    .sheet(item: $adding) { kind in
      ItemEditor(store: store, item: EquipmentItem(id: SiteIO.newID(), tag: store.nextTag(kind), kind: kind))
    }
    .sheet(item: $editing) { item in ItemEditor(store: store, item: item) }
    .sheet(item: $share) { s in ShareSheet(items: [s.url]) }
    .sheet(isPresented: $pickingJob) { OfficeJobPicker(store: store, houseName: house.name) }
    .sheet(isPresented: $pickingCloud) {
      OneDriveFolderPicker { r in OneDriveRoot.ref = r; officeName = OfficeTarget.name }
    }
    .fileImporter(isPresented: $pickingOffice, allowedContentTypes: [.folder]) { r in
      switch r {
      case .success(let url):
        do { try OfficeFolder.remember(url); officeName = OfficeTarget.name } catch { store.error = "That folder can't be remembered: " + error.localizedDescription }
      case .failure(let e): store.error = e.localizedDescription
      }
    }
    .alert("Sent to \(officeDone?.jobFolder ?? "")", isPresented: Binding(get: { officeDone != nil }, set: { if !$0 { officeDone = nil } })) {
      Button("OK") { officeDone = nil }
    } message: { Text(((officeDone?.written ?? []) + (officeDone?.skipped ?? [])).joined(separator: "\n")) }
    .alert("Something went wrong", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
      Button("OK") { store.error = nil }
    } message: { Text(store.error ?? "") }
  }

  // MARK: Equipment tab

  private var shownItems: [EquipmentItem] {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    return store.site.items.filter { it in
      (filterKind == nil || it.kind == filterKind) &&
      (!onlyMissing || !missingInfo(it).isEmpty) &&
      (q.isEmpty || it.tag.lowercased().contains(q) || it.summary.lowercased().contains(q) || it.location.lowercased().contains(q))
    }
  }

  /// what still has to be filled in for an item before it can be drawn and ordered
  private func missingInfo(_ item: EquipmentItem) -> [String] { JobManagerExport.missing(item) }

  private func chip(_ title: String, on: Bool, warn: Bool = false, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title).font(.subheadline.weight(on ? .semibold : .regular))
        .foregroundStyle(on ? Color.white : (warn ? Fieldwork.amber : Fieldwork.ink))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(on ? Fieldwork.navy : Fieldwork.card, in: Capsule())
        .overlay(Capsule().strokeBorder(on ? Color.clear : Fieldwork.rule))
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(on ? .isSelected : [])
  }

  @ViewBuilder private var equipmentSections: some View {
    let all = store.site.items
    let missingCount = all.filter { !missingInfo($0).isEmpty }.count
    Section {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(Fieldwork.secondary)
        TextField("Search tag, make, size", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
        if !query.isEmpty {
          Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Fieldwork.secondary) }
            .buttonStyle(.plain).accessibilityLabel("Clear search")
        }
      }
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          chip("All \(all.count)", on: filterKind == nil && !onlyMissing) { filterKind = nil; onlyMissing = false }
          if missingCount > 0 {
            chip("Missing \(missingCount)", on: onlyMissing, warn: true) { onlyMissing.toggle() }
          }
          ForEach(EquipmentKind.allCases) { k in
            let n = all.filter { $0.kind == k }.count
            if n > 0 {
              chip("\(k.plural) \(n)", on: filterKind == k) { filterKind = filterKind == k ? nil : k }
            }
          }
        }.padding(.vertical, 2)
      }
      .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
    }
    let heard = HeardItems.suggestions(store.site)
    if !heard.isEmpty {
      Section {
        ForEach(heard) { h in
          HStack(spacing: 10) {
            Image(systemName: "waveform").foregroundStyle(Fieldwork.blue).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
              Text(h.name).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink).lineLimit(2)
              if let t = h.time { Text("said at " + WalkVideoPlayer.clock(t)).font(.caption).foregroundStyle(Fieldwork.secondary) }
            }
            Spacer(minLength: 4)
            Menu {
              if let g = h.guess {
                Button { addHeard(h, as: g) } label: { Label("Add as \(g.title.lowercased())", systemImage: g.symbol) }
                Divider()
              }
              ForEach(EquipmentKind.allCases.filter { $0 != h.guess }) { k in
                Button { addHeard(h, as: k) } label: { Label(k.title, systemImage: k.symbol) }
              }
              Divider()
              Button("Not equipment", systemImage: "xmark", role: .destructive) { dismissHeard(h) }
            } label: { Label("Add", systemImage: "plus.circle.fill").font(.subheadline.weight(.semibold)) }
          }
        }
      } header: { Text("Heard in the walk video (\(heard.count))") } footer: {
        Text("Things you named in the video that aren't in the register yet. Add makes the item with a photo from the video at that moment.")
      }
    }
    if all.isEmpty {
      Section {
        VStack(alignment: .leading, spacing: 10) {
          Text("No equipment yet").font(.headline)
          Text("Tap Add to record a pump, valve, pipe or panel: tag, nameplate photo and sizes. Scan object makes a 3D model of it.")
            .font(.subheadline).foregroundStyle(Fieldwork.secondary)
          Menu {
            ForEach(EquipmentKind.allCases) { k in
              Button { adding = k } label: { Label(k.title, systemImage: k.symbol) }
            }
          } label: { Label("Add equipment", systemImage: "plus.circle.fill").font(.headline) }
        }.padding(.vertical, 6)
      }
    } else if shownItems.isEmpty {
      Section { Text("Nothing matches. Clear the search or the filter.").foregroundStyle(Fieldwork.secondary) }
    }
    ForEach(EquipmentKind.allCases) { kind in
      let list = shownItems.filter { $0.kind == kind }.sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }
      if !list.isEmpty {
        Section(kind.plural) {
          ForEach(list) { item in
            Button { editing = item } label: { equipmentRow(item) }.buttonStyle(.plain)
              .swipeActions { Button("Delete", role: .destructive) { store.delete(item) } }
          }
        }
      }
    }
  }

  private func equipmentRow(_ item: EquipmentItem) -> some View {
    let miss = missingInfo(item)
    let photo = item.photos.first.flatMap { SiteIO.isSafe($0) ? store.folder.appendingPathComponent($0) : nil }
    return HStack(spacing: 12) {
      ItemThumb(url: photo, symbol: item.kind.symbol)
      VStack(alignment: .leading, spacing: 2) {
        Text(item.summary.isEmpty ? item.tag : item.tag + " · " + item.summary)
          .font(.body.weight(.semibold)).foregroundStyle(Fieldwork.ink).lineLimit(2)
        if !miss.isEmpty {
          Text("Missing: " + miss.joined(separator: ", ")).font(.footnote).foregroundStyle(Fieldwork.amber)
        } else if item.condition != .none && item.condition != .good {
          Text(item.condition.title + (item.action.isEmpty ? "" : " · " + item.action)).font(.footnote)
            .foregroundStyle(item.condition.color).lineLimit(1)
        } else if !item.location.isEmpty {
          Text(item.location).font(.footnote).foregroundStyle(Fieldwork.secondary)
        }
      }
      Spacer(minLength: 4)
      if item.model3D != nil { ClarityTag(text: "3D", color: Fieldwork.green) }
    }
    .padding(.vertical, 2)
    .contentShape(Rectangle())
  }

  private func row(_ item: EquipmentItem) -> some View {
    HStack(spacing: 12) {
      Text(item.tag).font(.subheadline.monospaced().weight(.bold)).foregroundStyle(.white)
        .padding(.horizontal, 8).padding(.vertical, 4).background(Color(red: 0.08, green: 0.34, blue: 0.63), in: RoundedRectangle(cornerRadius: 6))
      VStack(alignment: .leading, spacing: 2) {
        Text(item.summary).font(.subheadline).lineLimit(2)
        if !item.location.isEmpty { Text(item.location).font(.caption).foregroundStyle(.secondary) }
      }
      Spacer()
      if item.condition != .none {
        Text(item.condition.title).font(.caption.weight(.bold)).foregroundStyle(item.condition.color)
      }
      if !item.photos.isEmpty { Image(systemName: "photo").font(.caption).foregroundStyle(.secondary) }
    }.contentShape(Rectangle())
  }

  private func exportPDF() {
    busy = true
    let site = store.site
    let lv = levels
    let folder = store.folder
    Task {
      let url = SiteReport.pdf(site: site, levels: lv, folder: folder)
      busy = false
      if let url { share = SiteShare(url: url) } else { store.error = "The PDF couldn't be made." }
    }
  }

  @ViewBuilder private var officeStatus: some View {
    if queue.sending == house.id && !busy {
      HStack(spacing: 10) {
        ProgressView()
        Text("Sending to the office folder…").font(.subheadline).foregroundStyle(Fieldwork.ink)
      }
    } else if let e = queue.entry(house.id) {
      VStack(alignment: .leading, spacing: 6) {
        Label(e.onlyScans ? "Scan zip waits for WiFi" : "Waiting to send · since " + e.queuedAt.formatted(date: .omitted, time: .shortened),
              systemImage: e.onlyScans ? "wifi" : "clock.arrow.circlepath")
          .font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.amber)
        Text(e.onlyScans ? "Register, photos and sketches went already. The scans (big file) go on their own on WiFi while the app is open."
             : queue.online ? "Goes on its own while the app is open. " + (e.lastError.map { "Last try: " + $0 } ?? "")
                          : "No signal. It goes on its own when the phone is back in signal and the app is open.")
          .font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(3)
        HStack(spacing: 16) {
          Button("Try now") { sendToOffice() }.font(.footnote.weight(.semibold)).buttonStyle(.borderless)
          Button("Don't send", role: .destructive) { queue.cancel(house.id) }.font(.footnote).buttonStyle(.borderless)
        }
      }.padding(.vertical, 2)
    } else if let d = queue.sent[house.id] {
      Label("Sent " + d.formatted(date: .abbreviated, time: .shortened), systemImage: "checkmark.circle.fill")
        .font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.green)
    } else if !queue.online {
      Label("No signal: Send will wait and go on its own", systemImage: "wifi.slash").font(.footnote).foregroundStyle(Fieldwork.secondary)
    }
  }

  private func addHeard(_ h: HeardItem, as kind: EquipmentKind) {
    var item = EquipmentItem(id: SiteIO.newID(), tag: HeardItems.tag(in: h.name, kind: kind) ?? store.nextTag(kind), kind: kind)
    item.location = h.name
    if let dn = h.name.range(of: "(?i)\\bDN\\s*(\\d{2,4})", options: .regularExpression) {
      item.values["DN"] = h.name[dn].filter(\.isNumber)
    }
    guard let t = h.time, SiteIO.isSafe(h.videoFile) else { editing = item; return }
    busyText = "Taking the photo from the video…"; busy = true
    let url = store.folder.appendingPathComponent(h.videoFile)
    let base = item
    Task {
      var made = base
      if let img = await HeardItems.frame(url, at: t), let name = store.savePhoto(img) { made.photos = [name] }
      busy = false; busyText = "Making the PDF…"
      editing = made
    }
  }

  private func dismissHeard(_ h: HeardItem) {
    var d = store.site.heardDismissed ?? []
    d.append(h.name)
    store.site.heardDismissed = d
    store.save()
  }

  private func signInMicrosoft() {
    Task {
      do {
        try await MSAccount.signIn()
        msSignedIn = MSAccount.signedIn
        msUser = MSAccount.user
        if OneDriveRoot.ref == nil { pickingCloud = true }
      } catch { store.error = error.localizedDescription }
    }
  }

  private func sendToOffice() {
    guard OfficeTarget.current() != nil else { if MSAccount.signedIn { pickingCloud = true } else { pickingOffice = true }; return }
    store.save()
    OfficeQueue.shared.start()
    guard queue.online else {
      queue.enqueue(house, error: "No signal")
      return
    }
    busyText = "Sending to the office folder…"; busy = true
    queue.sendNow(house.id) { r in
      busy = false; busyText = "Making the PDF…"
      store.site = SiteIO.load(store.houseURL)
      switch r {
      case .success(let res): officeDone = res
      case .failure(let e):
        store.error = e.localizedDescription + "\n\nIt will be sent on its own when the phone has signal and the app is open (see Office). If OneDrive keeps refusing, sign in again or pick the folder again (Change), or use Export PDF / Back up site and share to OneDrive."
      }
    }
  }

  private func exportJobManager() {
    let name = (store.site.jobNumber.isEmpty ? "Site" : store.site.jobNumber) + " - Job Manager import.json"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    do { try JobManagerExport.json(site: store.site, house: house).write(to: url, options: .atomic); share = SiteShare(url: url) }
    catch { store.error = error.localizedDescription }
  }

  private func exportBoQ() {
    let rows = SiteReport.boq(store.site)
    var csv = "Item,Qty,Unit,From\n"
    for r in rows { csv += "\"\(r.item)\",\(r.qty),\(r.unit),\"\(r.source)\"\n" }
    let name = (store.site.jobNumber.isEmpty ? "Site" : store.site.jobNumber) + " draft BoQ.csv"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    do { try csv.write(to: url, atomically: true, encoding: .utf8); share = SiteShare(url: url) }
    catch { store.error = error.localizedDescription }
  }
}

// MARK: - Item editor

struct ItemEditor: View {
  @ObservedObject var store: SiteStore
  @State var item: EquipmentItem
  @Environment(\.dismiss) private var dismiss
  @State private var camera: CameraPicker.Mode?
  @State private var readingPlate = false
  @State private var plateLines: [String] = []
  @State private var plateMode = false
  @State private var measuringFall = false

  init(store: SiteStore, item: EquipmentItem) {
    self.store = store
    _item = State(initialValue: item)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          VStack(alignment: .leading, spacing: 0) {
            if let p = item.photos.first, let img = store.image(p) {
              Image(uiImage: img).resizable().scaledToFill()
                .frame(height: 150).frame(maxWidth: .infinity).clipped()
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
              HStack(spacing: 6) {
                ClarityTag(text: item.kind.title)
                if item.model3D != nil { ClarityTag(text: "3D model", color: Fieldwork.green) }
                if item.condition != .none && item.condition != .good { ClarityTag(text: item.condition.title, color: item.condition == .poor ? Fieldwork.red : Fieldwork.amber) }
              }
              Text(item.summary.isEmpty ? item.tag : item.summary).font(.title3.weight(.bold)).foregroundStyle(Fieldwork.ink)
              if !item.location.isEmpty {
                Text(item.location).font(.subheadline).foregroundStyle(Fieldwork.secondary)
              }
              let missing = JobManagerExport.missing(item)
              if !missing.isEmpty {
                Label("Still needed: " + missing.joined(separator: ", "), systemImage: "exclamationmark.circle.fill")
                  .font(.footnote.weight(.semibold)).foregroundStyle(Fieldwork.amber)
                  .padding(.horizontal, 10).padding(.vertical, 6)
                  .background(Fieldwork.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                  .padding(.top, 4)
              } else {
                Label("All the basics are in", systemImage: "checkmark.circle.fill")
                  .font(.footnote.weight(.semibold)).foregroundStyle(Fieldwork.green).padding(.top, 4)
              }
            }.padding(14)
          }
          .listRowInsets(EdgeInsets())
        }
        Section {
          HStack {
            Text("Tag").foregroundStyle(Fieldwork.secondary)
            Spacer()
            TextField("Tag", text: $item.tag).multilineTextAlignment(.trailing).font(.body.monospaced().weight(.bold))
              .foregroundStyle(Fieldwork.navy)
              .textInputAutocapitalization(.characters)
          }
          TextField("Where (e.g. Pump 1 delivery)", text: $item.location)
        } header: { ClaritySectionLabel(text: "Tag and place") }
        Section {
          HStack(spacing: 10) {
            Button {
              plateMode = true
              camera = .photo
            } label: { ClarityTileLabel(title: readingPlate ? "Reading…" : "Read nameplate", systemImage: "text.viewfinder") }
              .buttonStyle(ClarityTileButtonStyle()).disabled(readingPlate)
            Button { plateMode = false; camera = .photo } label: { ClarityTileLabel(title: "Add photo", systemImage: "camera.fill") }
              .buttonStyle(ClarityTileButtonStyle(filled: false))
          }
          .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
          if !plateLines.isEmpty {
            DisclosureGroup("Text found (\(plateLines.count) lines)") {
              Text(plateLines.joined(separator: "\n")).font(.caption.monospaced())
            }
          }
        } footer: { Text("Take a photo of the plate. Fields that are still empty are filled from it; check them before saving.") }

        Section {
          ForEach(item.kind.fields, id: \.self) { key in
            HStack {
              Text(key).foregroundStyle(Fieldwork.secondary)
              Spacer()
              TextField(key, text: Binding(get: { item.values[key] ?? "" }, set: { item.values[key] = $0 }))
                .multilineTextAlignment(.trailing)
                .keyboardType(isNumeric(key) ? .decimalPad : .default)
            }
          }
          if item.kind == .valve, let od = Double(item.value("Pipe OD (mm)").replacingOccurrences(of: ",", with: ".")), od > 0 {
            if let s = PipeSizes.suggest(od: od) {
              Button {
                item.values["DN"] = String(s.dn)
              } label: { Label("Pipe OD \(Int(od)) mm suggests DN\(s.dn) – use it", systemImage: "wand.and.stars") }
            } else {
              Text("No standard size within 6 % of \(Int(od)) mm. Check the measurement.").font(.footnote).foregroundStyle(Fieldwork.amber)
            }
          }
          if item.kind == .pipe {
            Button { measuringFall = true } label: { Label("Measure the fall with the phone", systemImage: "level") }
          }
          if !item.kind.typePicks.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 8) {
                ForEach(item.kind.typePicks, id: \.self) { t in
                  let on = item.value("Type") == t
                  Button { item.values["Type"] = t } label: {
                    Text(t).font(.footnote.weight(.semibold))
                      .padding(.horizontal, 12).padding(.vertical, 7)
                      .foregroundStyle(on ? Color.white : Fieldwork.navy)
                      .background(on ? Fieldwork.navy : Fieldwork.navy.opacity(0.08), in: Capsule())
                  }.buttonStyle(.plain)
                }
              }.padding(.vertical, 2)
            }
          }
        } header: { ClaritySectionLabel(text: item.kind.title) }

        if item.kind == .valve || item.kind == .fitting || item.kind == .pipe || item.kind == .flowMeter {
          if item.kind == .valve {
            Section { Text("Order name: \(valveName)").font(.footnote.monospaced()).foregroundStyle(.secondary) }
          }
          FlangeSection(item: $item)
        }

        Section {
          Picker("Rating", selection: $item.condition) {
            ForEach(ItemCondition.allCases) { Text($0.title).tag($0) }
          }.pickerStyle(.segmented)
          if item.condition != .none && item.condition != .good {
            TextField("What is wrong", text: $item.problem, axis: .vertical)
            TextField("Action (e.g. replace gasket and bolt set)", text: $item.action, axis: .vertical)
          }
        } header: { ClaritySectionLabel(text: "Condition") }

        EquipmentModelSection(store: store, item: $item)

        Section {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
              ForEach(item.photos, id: \.self) { p in
                if let img = store.image(p) {
                  Image(uiImage: img).resizable().scaledToFill().frame(width: 110, height: 110).clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contextMenu { Button("Remove photo", role: .destructive) { item.photos.removeAll { $0 == p } } }
                }
              }
              Button { plateMode = false; camera = .photo } label: {
                VStack(spacing: 6) {
                  Image(systemName: "camera.fill").font(.title3)
                  Text("Add photo").font(.caption.weight(.semibold))
                }
                .foregroundStyle(Fieldwork.blue)
                .frame(width: 110, height: 110)
                .background(Fieldwork.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Fieldwork.blue.opacity(0.35), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
              }.buttonStyle(.plain)
            }.padding(.vertical, 2)
          }
        } header: { ClaritySectionLabel(text: "Photos (\(item.photos.count))") }
      }
      .scrollContentBackground(.hidden)
      .background(Fieldwork.paper)
      .tint(Fieldwork.blue)
      .navigationTitle(item.tag)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button {
            var c = item
            // the 3D model may have finished building while this editor was open
            if let cur = store.site.items.first(where: { $0.id == item.id }) { c.model3D = cur.model3D }
            store.upsert(c)
            dismiss()
          } label: { Text("Save").bold() }
        }
      }
      .sheet(isPresented: $measuringFall) {
        SlopeMeterSheet(onSave: { _, text in
          item.values["Fall"] = text
          measuringFall = false
        }, onClose: { measuringFall = false })
      }
      .fullScreenCover(item: Binding(get: { camera.map { CameraBox(mode: $0) } }, set: { camera = $0?.mode })) { box in
        CameraPicker(mode: box.mode, onPhoto: { image in gotPhoto(image) }, onVideo: { _ in }, onDone: { camera = nil }).ignoresSafeArea()
      }
    }
  }

  private var valveName: String {
    var parts: [String] = []
    if !item.value("DN").isEmpty { parts.append("DN" + item.value("DN")) }
    if !item.value("PN").isEmpty { parts.append(pnText(item.value("PN"))) }
    if !item.value("Ends").isEmpty { parts.append(item.value("Ends").uppercased()) }
    let type = item.value("Type").uppercased()
    parts.append(type.isEmpty ? "VALVE" : (type.contains("VALVE") ? type : type + " VALVE"))
    return parts.joined(separator: " ")
  }

  private func isNumeric(_ key: String) -> Bool {
    ["Power (kW)", "Speed (rpm)", "Pipe OD (mm)", "DN", "PN", "Length (m)", "Current (A)", "Starters", "Suction DN", "Delivery DN", "DN 2 (reducer, tee)",
     "Diameter (mm)", "Height (mm)", "Volume (kL)", "Inlet DN", "Outlet DN", "SWL (t)", "Beam height (mm)", "Span (mm)", "kVA", "Tank (L)",
     "Main breaker (A)", "Width (mm)", "Length (mm)", "Depth / height (mm)"].contains(key)
  }

  private func gotPhoto(_ image: UIImage) {
    if let p = store.savePhoto(image) { item.photos.append(p) }
    guard plateMode else { return }
    readingPlate = true
    Task {
      let lines = await Nameplate.read(image)
      plateLines = lines
      for (k, v) in Nameplate.map(lines, kind: item.kind) where item.value(k).isEmpty { item.values[k] = v }
      readingPlate = false
      if lines.isEmpty { store.error = "No text found on the photo. Get closer so the plate fills the picture, and keep it sharp." }
    }
  }
}

private struct CameraBox: Identifiable {
  let mode: CameraPicker.Mode
  var id: String { mode == .photo ? "photo" : "video" }
}

// MARK: - Walk-around videos

struct WalkVideosScreen: View {
  @ObservedObject var store: SiteStore
  @State private var recording = false
  @State private var walking = false
  @State private var working: String?
  @State private var newName = ""

  var body: some View {
    List {
      Section {
        Button { walking = true } label: { Label("Record walk video with tracking", systemImage: "figure.walk.motion").font(.headline) }
          .disabled(!ARWorldTrackingConfiguration.isSupported)
        Button { recording = true } label: { Label("Record plain video", systemImage: "video") }
      } footer: {
        Text("With tracking, the app also saves where you walked and what you pointed at, so it can draw the site plan and pin each name you say. " + "Walk the site and talk: \u{201C}That is the suction pipe, DN150. That is the delivery main going out to the road.\u{201D} The app turns your words into text on the phone and keeps the names for the scan.")
      }
      if let working { Section { HStack { ProgressView(); Text(working).padding(.leading, 8) } } }
      ForEach(store.site.videos.sorted { $0.createdAt > $1.createdAt }) { v in
        Section(v.createdAt.formatted(date: .abbreviated, time: .shortened) + (v.track != nil ? " · tracked" : "")) {
          NavigationLink { WalkVideoPlayer(store: store, video: v) } label: { Label("Play video", systemImage: "play.rectangle.fill").font(.headline) }
          if v.transcript.isEmpty {
            Text("No words picked up yet.").font(.footnote).foregroundStyle(.secondary)
            Button("Transcribe again") { transcribe(v) }
          } else {
            DisclosureGroup("What was said") { Text(v.transcript).font(.footnote) }
            if v.lines == nil { Button("Transcribe again (adds tap-to-jump times)") { transcribe(v) } }
          }
          ForEach(v.names, id: \.self) { n in
            Label(n, systemImage: "tag").swipeActions {
              Button("Remove", role: .destructive) { var c = v; c.names.removeAll { $0 == n }; store.upsert(c) }
            }
          }
          HStack {
            TextField("Add a name (e.g. Suction pipe DN150)", text: $newName)
            Button("Add") {
              let n = newName.trimmingCharacters(in: .whitespaces)
              guard !n.isEmpty else { return }
              var c = v; c.names.append(n); store.upsert(c); newName = ""
            }
          }
          Button("Delete video", role: .destructive) { store.delete(v) }
        }
      }
    }
    .clarityScreen()
    .navigationTitle("Walk-around video")
    .navigationBarTitleDisplayMode(.inline)
    .fullScreenCover(isPresented: $walking) {
      WalkRecordScreen(houseURL: store.houseURL) { url, track in
        walking = false
        if let url, let track { gotTracked(url, track) }
      }
    }
    .fullScreenCover(isPresented: $recording) {
      CameraPicker(mode: .video, onPhoto: { _ in }, onVideo: { url in gotVideo(url) }, onDone: { recording = false }).ignoresSafeArea()
    }
  }

  private func gotTracked(_ url: URL, _ track: WalkTrackFile) {
    guard let file = store.importVideo(url) else { return }
    try? FileManager.default.removeItem(at: url)
    let trackPath = (file as NSString).deletingPathExtension + ".walk.json"
    do { try track.write(to: store.folder.appendingPathComponent(trackPath)) } catch { store.error = "The walk track wasn't saved: \(error.localizedDescription)" }
    var v = WalkVideo(id: SiteIO.newID(), file: file)
    v.track = trackPath
    store.upsert(v)
    transcribe(v)
  }

  private func gotVideo(_ url: URL) {
    guard let file = store.importVideo(url) else { return }
    let v = WalkVideo(id: SiteIO.newID(), file: file)
    store.upsert(v)
    transcribe(v)
  }

  private func transcribe(_ v: WalkVideo) {
    working = "Listening to the video…"
    let url = store.folder.appendingPathComponent(v.file)
    Task {
      do {
        let (text, lines) = try await WalkTranscriber.transcribe(url)
        var c = store.site.videos.first { $0.id == v.id } ?? v
        c.transcript = text
        c.lines = lines
        let found = WalkTranscriber.names(from: text)
        for n in found where !c.names.contains(n) { c.names.append(n) }
        store.upsert(c)
        if found.isEmpty { store.error = "No \u{201C}that is the…\u{201D} phrases found. Add the names by hand below the video." }
      } catch {
        store.error = "Transcribing failed: \(error.localizedDescription)"
      }
      working = nil
    }
  }
}

// MARK: - Walk-around video player (play back, jump to what was said, grab a frame)

struct WalkVideoPlayer: View {
  @ObservedObject var store: SiteStore
  let video: WalkVideo
  /// seconds to start at (from the site plan)
  var startAt: Double? = nil
  @State private var player: AVPlayer?
  @State private var now: Double = 0
  @State private var observer: Any?
  @State private var grabbed: UIImage?
  @State private var message: String?

  private var url: URL { store.folder.appendingPathComponent(video.file) }
  private var current: WalkVideo { store.site.videos.first { $0.id == video.id } ?? video }

  var body: some View {
    VStack(spacing: 0) {
      if let player {
        VideoPlayer(player: player).aspectRatio(9 / 16, contentMode: .fit).frame(maxHeight: 380).background(Color.black)
      } else {
        Color.black.frame(height: 300).overlay(ProgressView().tint(.white))
      }
      HStack {
        Button { grab() } label: { Label("Grab frame", systemImage: "camera.viewfinder") }.buttonStyle(.borderedProminent)
        Spacer()
        Text(Self.clock(now)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
      }.padding(.horizontal, 16).padding(.vertical, 10)
      List {
        if let lines = current.lines, !lines.isEmpty {
          Section("What was said · tap a line to jump there") {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
              let playing = now >= l.t && (i + 1 >= lines.count || now < lines[i + 1].t)
              Button { seek(l.t) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                  Text(Self.clock(l.t)).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.blue).frame(width: 44, alignment: .leading)
                  Text(l.text).font(.subheadline).foregroundStyle(playing ? Color.primary : Color.secondary)
                }
              }.buttonStyle(.plain).listRowBackground(playing ? Color.blue.opacity(0.12) : nil)
            }
          }
        } else if !current.transcript.isEmpty {
          Section("What was said") {
            Text(current.transcript).font(.footnote)
            Text("This video was transcribed before times were kept. Use Transcribe again on the video list to get tap-to-jump lines.").font(.caption).foregroundStyle(.secondary)
          }
        }
        if !current.names.isEmpty {
          Section("Names") { ForEach(current.names, id: \.self) { Label($0, systemImage: "tag") } }
        }
      }
    }
    .clarityScreen()
    .navigationTitle(video.createdAt.formatted(date: .abbreviated, time: .shortened))
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      let p = AVPlayer(url: url)
      observer = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { t in now = t.seconds.isFinite ? t.seconds : 0 }
      player = p
      if let startAt { seek(startAt) }
    }
    .onDisappear {
      player?.pause()
      if let observer { player?.removeTimeObserver(observer) }
      observer = nil
    }
    .sheet(isPresented: Binding(get: { grabbed != nil }, set: { if !$0 { grabbed = nil } })) {
      if let grabbed { GrabbedFrameSheet(store: store, image: grabbed, time: now) { m in message = m; self.grabbed = nil } }
    }
    .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("OK") { message = nil } }
  }

  private func seek(_ t: Double) {
    player?.seek(to: CMTime(seconds: max(0, t - 0.4), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    player?.play()
  }

  private func grab() {
    player?.pause()
    let at = player?.currentTime() ?? .zero
    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = .zero
    gen.requestedTimeToleranceAfter = .zero
    Task {
      do {
        let (cg, _) = try await gen.image(at: at)
        grabbed = UIImage(cgImage: cg)
      } catch {
        message = "Couldn't grab the frame: \(error.localizedDescription)"
      }
    }
  }

  static func clock(_ t: Double) -> String {
    let s = Int(max(0, t))
    return String(format: "%d:%02d", s / 60, s % 60)
  }
}

/// what to do with a frame grabbed from the walk-around video
struct GrabbedFrameSheet: View {
  @ObservedObject var store: SiteStore
  let image: UIImage
  let time: Double
  let done: (String?) -> Void
  @State private var newKind: EquipmentKind?

  var body: some View {
    NavigationStack {
      List {
        Section { Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 260).frame(maxWidth: .infinity) }
        Section("Add this frame to") {
          if store.site.items.isEmpty {
            Text("No equipment in the register yet. Start a new item below.").font(.footnote).foregroundStyle(.secondary)
          }
          ForEach(store.site.items.sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }) { item in
            Button { add(to: item) } label: {
              HStack { Text(item.tag).bold().foregroundStyle(.blue); Text(item.summary).lineLimit(1); Spacer(); Image(systemName: "plus.circle") }
            }.buttonStyle(.plain)
          }
        }
        Section("New item from this frame") {
          ForEach(EquipmentKind.allCases) { k in
            Button { newItem(k) } label: { Label(k.title, systemImage: k.symbol) }
          }
        }
      }
      .clarityScreen()
      .navigationTitle("Frame at \(WalkVideoPlayer.clock(time))")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done(nil) } } }
    }
  }

  private func add(to item: EquipmentItem) {
    guard let path = store.savePhoto(image) else { done(nil); return }
    var c = item
    c.photos.append(path)
    store.upsert(c)
    done("Frame added to \(item.tag).")
  }

  private func newItem(_ kind: EquipmentKind) {
    guard let path = store.savePhoto(image) else { done(nil); return }
    var item = EquipmentItem(id: SiteIO.newID(), tag: store.nextTag(kind), kind: kind)
    item.photos = [path]
    item.location = "From walk-around video at \(WalkVideoPlayer.clock(time))"
    store.upsert(item)
    done("\(item.tag) added to the register with this frame. Fill in its details in the site register.")
  }
}

// MARK: - Back up a site to Files (OneDrive, iCloud Drive, On My iPhone)

struct FolderExporter: UIViewControllerRepresentable {
  let url: URL
  let onDone: (Bool) -> Void
  func makeCoordinator() -> Coordinator { Coordinator(url: url, onDone: onDone) }
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let vc = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    vc.delegate = context.coordinator
    return vc
  }
  func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let url: URL
    let onDone: (Bool) -> Void
    init(url: URL, onDone: @escaping (Bool) -> Void) { self.url = url; self.onDone = onDone }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      FolderZipper.removeArchive(url); onDone(true)
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
      FolderZipper.removeArchive(url); onDone(false)
    }
  }
}

enum SiteBackup {
  /// "Backed up 5 Dec 14:20" or a warning when scans are newer than the last backup
  static func status(_ house: HouseProject) -> (text: String, ok: Bool) {
    let last = SiteIO.load(house.url).lastBackup
    let newest = house.sessions.map(\.startedAt).max()
    guard let last else { return (house.sessions.isEmpty ? "Not backed up yet" : "Not backed up yet · back up before the app is re-signed", house.sessions.isEmpty) }
    let when = last.formatted(date: .abbreviated, time: .shortened)
    if let newest, newest > last { return ("Last backup \(when) · newer scans not backed up", false) }
    return ("Backed up \(when)", true)
  }

  static func markDone(_ house: HouseProject) {
    var s = SiteIO.load(house.url)
    s.lastBackup = Date()
    try? SiteIO.save(s, house.url)
  }
}

// MARK: - Report (PDF + BoQ)

enum SiteReport {
  struct BoQRow { var item: String; var qty: String; var unit: String; var source: String }

  static func boq(_ site: SiteFile) -> [BoQRow] {
    var counts: [String: (Double, String, [String])] = [:]
    var order: [String] = []
    func add(_ key: String, _ qty: Double, _ unit: String, _ tag: String) {
      if counts[key] == nil { order.append(key); counts[key] = (0, unit, []) }
      counts[key]!.0 += qty
      counts[key]!.2.append(tag)
    }
    for i in site.items.sorted(by: { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }) {
      switch i.kind {
      case .valve:
        let dn = i.value("DN"), pn = i.value("PN")
        let type = i.value("Type").isEmpty ? "valve" : i.value("Type").lowercased() + (i.value("Type").lowercased().contains("valve") ? "" : " valve")
        add("\(dn.isEmpty ? "" : "DN\(dn) ")\(pn.isEmpty ? "" : pnText(pn) + " ")\(type)", 1, "no", i.tag)
        if !dn.isEmpty { add("DN\(dn) gasket and bolt set", 2, "no", i.tag) }
      case .pump: add(["Pump", i.value("Make"), i.value("Model")].filter { !$0.isEmpty }.joined(separator: " "), 1, "no", i.tag)
      case .motor: add(["Motor", i.value("Power (kW)").isEmpty ? "" : i.value("Power (kW)") + " kW", i.value("Speed (rpm)").isEmpty ? "" : i.value("Speed (rpm)") + " rpm"].filter { !$0.isEmpty }.joined(separator: " "), 1, "no", i.tag)
      case .flowMeter: add("\(i.value("DN").isEmpty ? "" : "DN\(i.value("DN")) ")flow meter", 1, "no", i.tag)
      case .gauge: add("Pressure gauge \(i.value("Range"))".trimmingCharacters(in: .whitespaces), 1, "no", i.tag)
      case .panel: add("Panel / MCC \(i.value("Name"))".trimmingCharacters(in: .whitespaces), 1, "no", i.tag)
      case .pipe:
        let len = Double(i.value("Length (m)").replacingOccurrences(of: ",", with: ".")) ?? 0
        add("\(i.value("DN").isEmpty ? "" : "DN\(i.value("DN")) ")\(i.value("Material").isEmpty ? "" : i.value("Material") + " ")pipe", len, "m", i.tag)
      case .fitting:
        let dn2 = i.value("DN 2 (reducer, tee)")
        add([i.value("DN").isEmpty ? "" : "DN" + i.value("DN") + (dn2.isEmpty ? "" : "×" + dn2), pnText(i.value("PN")), i.value("Type").isEmpty ? "fitting" : i.value("Type").lowercased()].filter { !$0.isEmpty }.joined(separator: " "), 1, "no", i.tag)
      case .cableTray:
        let len = Double(i.value("Length (m)").replacingOccurrences(of: ",", with: ".")) ?? 0
        add("\(i.value("Width (mm)").isEmpty ? "" : i.value("Width (mm)") + " mm ")\(i.value("Type").isEmpty ? "" : i.value("Type").lowercased() + " ")cable tray", len, "m", i.tag)
      case .tank, .hoist, .generator, .kiosk, .civil:
        break // existing site items: listed in the register, not ordered
      }
      if (i.condition == .fair || i.condition == .poor) && !i.action.isEmpty {
        add("Repair \(i.tag): \(i.action)", 1, "item", i.tag)
      }
    }
    // pipe runs measured with the phone (centreline lengths, fittings counted)
    for r in site.pipeRuns ?? [] {
      let dn = r.dn.isEmpty ? "" : "DN\(r.dn) "
      let mat = r.material.isEmpty ? "" : r.material + " "
      add("\(dn)\(mat)pipe", r.totalM, "m", r.title)
      if r.count(.bend) > 0 { add("\(dn)90° bend", Double(r.count(.bend)), "no", r.title) }
      if r.count(.valve) > 0 { add("\(dn)valve", Double(r.count(.valve)), "no", r.title) }
      if r.count(.tee) > 0 { add("\(dn)equal tee", Double(r.count(.tee)), "no", r.title) }
      if r.count(.flange) > 0 { add("\(dn)flange / end", Double(r.count(.flange)), "no", r.title) }
    }
    return order.map { k in
      let c = counts[k]!
      let q = c.0 == c.0.rounded() ? String(Int(c.0)) : String(format: "%.1f", c.0)
      return BoQRow(item: k, qty: q, unit: c.1, source: c.2.joined(separator: " "))
    }
  }

  static func pdf(site: SiteFile, levels: [SiteLevel], folder: URL) -> URL? {
    let page = CGRect(x: 0, y: 0, width: 595, height: 842)
    let margin: CGFloat = 40
    let blue = UIColor(red: 0.08, green: 0.34, blue: 0.63, alpha: 1)
    let grey = UIColor(white: 0.4, alpha: 1)
    let name = (site.jobNumber.isEmpty ? "Site" : site.jobNumber) + " equipment register.pdf"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    let fmt = UIGraphicsPDFRendererFormat()
    fmt.documentInfo = [kCGPDFContextTitle as String: "Equipment register \(site.jobNumber) \(site.siteName)", kCGPDFContextCreator as String: "Clarity Site"]
    let renderer = UIGraphicsPDFRenderer(bounds: page, format: fmt)
    let items = site.items.sorted { ($0.kind.rawValue, $0.tag) < ($1.kind.rawValue, $1.tag) }

    func attrs(_ size: CGFloat, _ weight: UIFont.Weight = .regular, _ color: UIColor = .black) -> [NSAttributedString.Key: Any] {
      [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color]
    }
    func draw(_ s: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ a: [NSAttributedString.Key: Any]) -> CGFloat {
      let str = NSAttributedString(string: s, attributes: a)
      let r = str.boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
      str.draw(with: CGRect(x: x, y: y, width: w, height: ceil(r.height)), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
      return ceil(r.height)
    }

    do {
      try renderer.writePDF(to: url) { ctx in
        var y: CGFloat = 0
        var pageNo = 0
        func newPage() {
          ctx.beginPage()
          pageNo += 1
          _ = draw("CLARITY", margin, 24, 200, attrs(14, .heavy, blue))
          _ = draw("\(site.jobNumber)  \(site.siteName)   ·   page \(pageNo)", margin + 200, 27, page.width - 2 * margin - 200, attrs(9, .regular, grey))
          UIColor(white: 0.8, alpha: 1).setFill()
          UIRectFill(CGRect(x: margin, y: 46, width: page.width - 2 * margin, height: 0.7))
          y = 62
        }
        func ensure(_ h: CGFloat) { if y + h > page.height - margin { newPage() } }
        func heading(_ s: String) { ensure(40); y += 6; y += draw(s, margin, y, 500, attrs(16, .bold, blue)) + 8 }

        // cover
        newPage()
        y = 140
        y += draw("Equipment register", margin, y, 500, attrs(30, .heavy)) + 10
        y += draw(site.siteName.isEmpty ? "Site" : site.siteName, margin, y, 500, attrs(18, .semibold, blue)) + 6
        if !site.jobNumber.isEmpty { y += draw("Job \(site.jobNumber)", margin, y, 500, attrs(13)) + 4 }
        if !site.client.isEmpty { y += draw("Client: \(site.client)", margin, y, 500, attrs(13)) + 4 }
        if let l = site.location {
          if let st = l.station { y += draw("Station GPS: \(st.text)", margin, y, 500, attrs(11)) + 3 }
          if let g = l.gate { y += draw("Gate GPS: \(g.text)", margin, y, 500, attrs(11)) + 3 }
          if !l.access.isEmpty { y += draw("Access: \(l.access)", margin, y, 500, attrs(11)) + 3 }
        }
        y += draw(Date().formatted(date: .long, time: .omitted), margin, y, 500, attrs(12, .regular, grey)) + 24
        for k in EquipmentKind.allCases {
          let n = items.filter { $0.kind == k }.count
          if n > 0 { y += draw("\(k.plural): \(n)", margin, y, 500, attrs(12)) + 3 }
        }
        y += 18
        _ = draw("Made with Clarity Site from the site scan and walk-around. Check sizes on site before ordering.", margin, y, 500, attrs(9, .regular, grey))

        // register table
        newPage()
        heading("Register")
        let cols: [CGFloat] = [margin, margin + 60, margin + 150, margin + 430]
        func header() {
          _ = draw("Tag", cols[0], y, 60, attrs(9, .bold, grey)); _ = draw("Item", cols[1], y, 90, attrs(9, .bold, grey))
          _ = draw("Details", cols[2], y, 280, attrs(9, .bold, grey)); _ = draw("Condition", cols[3], y, 90, attrs(9, .bold, grey))
          y += 16
        }
        header()
        for i in items {
          let details = i.summary + (i.location.isEmpty ? "" : " — " + i.location)
          let h = max(14, NSAttributedString(string: details, attributes: attrs(10)).boundingRect(with: CGSize(width: 270, height: 999), options: .usesLineFragmentOrigin, context: nil).height) + 6
          if y + h > page.height - margin { newPage(); header() }
          _ = draw(i.tag, cols[0], y, 60, attrs(10, .bold, blue)); _ = draw(i.kind.title, cols[1], y, 90, attrs(10))
          _ = draw(details, cols[2], y, 270, attrs(10)); _ = draw(i.condition == .none ? "–" : i.condition.title, cols[3], y, 90, attrs(10, .semibold))
          y += h
        }

        // items with photos
        heading("Items and photos")
        for i in items {
          let photo = i.photos.first.flatMap { p -> UIImage? in SiteIO.isSafe(p) ? UIImage(contentsOfFile: folder.appendingPathComponent(p).path) : nil }
          ensure(photo == nil ? 120 : 200)
          let top = y
          var tx = margin
          if let photo {
            let w: CGFloat = 220, h = min(180, w * photo.size.height / max(photo.size.width, 1))
            photo.draw(in: CGRect(x: margin, y: y, width: w, height: h))
            tx = margin + w + 16
          }
          var ty = top
          ty += draw("\(i.tag)  \(i.kind.title)", tx, ty, page.width - margin - tx, attrs(13, .bold, blue)) + 4
          if !i.location.isEmpty { ty += draw(i.location, tx, ty, page.width - margin - tx, attrs(10, .regular, grey)) + 4 }
          for k in i.kind.fields where !i.value(k).isEmpty {
            ty += draw("\(k): \(i.value(k))", tx, ty, page.width - margin - tx, attrs(10)) + 2
          }
          if i.condition != .none {
            ty += 4
            ty += draw("Condition: \(i.condition.title)\(i.problem.isEmpty ? "" : " — " + i.problem)", tx, ty, page.width - margin - tx, attrs(10, .semibold)) + 2
            if !i.action.isEmpty { ty += draw("Action: \(i.action)", tx, ty, page.width - margin - tx, attrs(10)) + 2 }
          }
          y = max(ty, top + (photo == nil ? 0 : 184)) + 16
        }

        // levels
        if !levels.isEmpty {
          heading("Levels, tapes and slopes")
          for l in levels {
            ensure(18)
            _ = draw(l.display, margin, y, 90, attrs(10, .bold))
            y += draw("\(l.text) — \(l.room)", margin + 100, y, 395, attrs(10)) + 4
          }
        }

        // condition summary
        let rated = items.filter { $0.condition == .fair || $0.condition == .poor }
        if !rated.isEmpty {
          heading("Condition: items needing work")
          for i in rated {
            ensure(30)
            y += draw("\(i.tag) (\(i.condition.title)): \(i.problem.isEmpty ? "see photo" : i.problem)\(i.action.isEmpty ? "" : ". Action: " + i.action)", margin, y, 515, attrs(10)) + 6
          }
        }

        // BoQ
        let rows = boq(site)
        if !rows.isEmpty {
          heading("Draft bill of quantities")
          _ = draw("Item", margin, y, 300, attrs(9, .bold, grey)); _ = draw("Qty", margin + 310, y, 50, attrs(9, .bold, grey))
          _ = draw("From", margin + 380, y, 135, attrs(9, .bold, grey)); y += 16
          for r in rows {
            ensure(18)
            let h = draw(r.item, margin, y, 300, attrs(10))
            _ = draw("\(r.qty) \(r.unit)", margin + 310, y, 60, attrs(10, .semibold))
            _ = draw(r.source, margin + 380, y, 135, attrs(9, .regular, grey))
            y += max(h, 14) + 5
          }
          y += 8
          _ = draw("Quantities from the site register. Prices to be added from the supplier list at the office.", margin, y, 515, attrs(9, .regular, grey))
        }
      }
      return url
    } catch {
      return nil
    }
  }
}

// MARK: - Spirit level / slope (phone's motion sensor, like the Measure app's level)

@MainActor
final class SlopeMeter: ObservableObject {
  /// degrees the phone's long edge rises towards its top; cross is the tilt across the phone
  @Published var along: Double = 0
  @Published var across: Double = 0
  @Published var available = true
  private let motion = CMMotionManager()
  private var offset = (0.0, 0.0)

  func start() {
    guard motion.isDeviceMotionAvailable else { available = false; return }
    motion.deviceMotionUpdateInterval = 1.0 / 30
    motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
      guard let self, let g = m?.gravity else { return }
      let a = asin(max(-1, min(1, -g.y))) * 180 / .pi
      let c = asin(max(-1, min(1, -g.x))) * 180 / .pi
      // smooth the reading so it settles like a bubble
      self.along += (a - self.offset.0 - self.along) * 0.15
      self.across += (c - self.offset.1 - self.across) * 0.15
    }
  }

  func stop() { motion.stopDeviceMotionUpdates() }

  /// zero on a surface you know is level (or flip the phone end for end and average)
  func zero() { offset = (offset.0 + along, offset.1 + across); along = 0; across = 0 }

  static func describe(_ deg: Double) -> String {
    if abs(deg) < 0.05 { return "Level (0.0\u{00B0})" }
    let t = tan(abs(deg) * .pi / 180)
    return String(format: "%@ %.1f\u{00B0} (%.0f mm per m, 1 in %.0f)", deg > 0 ? "Rising" : "Falling", abs(deg), t * 1000, 1 / t)
  }
}

struct SlopeMeterSheet: View {
  let onSave: (Float, String) -> Void
  let onClose: () -> Void
  @StateObject private var meter = SlopeMeter()
  @State private var held: Double?

  var body: some View {
    NavigationStack {
      VStack(spacing: 22) {
        Text("Lay the phone on the pipe (or stand it on its edge against it) with the top of the phone pointing along the pipe.")
          .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
        let deg = held ?? meter.along
        ZStack {
          Capsule().fill(Color.secondary.opacity(0.15)).frame(height: 56)
          Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 2, height: 56)
          Circle().fill(abs(deg) < 0.1 ? Color.green : Color.orange).frame(width: 44, height: 44)
            .offset(x: CGFloat(max(-140, min(140, -deg * 40))))
        }.padding(.horizontal, 24)
        Text(String(format: "%.1f\u{00B0}", deg)).font(.system(size: 64, weight: .bold, design: .rounded).monospacedDigit())
        Text(SlopeMeter.describe(deg)).font(.headline)
        if held == nil {
          Text(String(format: "Across the phone: %.1f\u{00B0}", meter.across)).font(.caption).foregroundStyle(.secondary)
        }
        if !meter.available { Text("Motion sensor not available.").foregroundStyle(.red) }
        HStack(spacing: 14) {
          Button(held == nil ? "Hold" : "Release") { held = held == nil ? meter.along : nil }.buttonStyle(.bordered)
          Button("Zero here") { meter.zero() }.buttonStyle(.bordered)
        }
        Button {
          let d = held ?? meter.along
          onSave(Float(d), "Slope " + SlopeMeter.describe(d))
        } label: { Label("Save reading", systemImage: "checkmark.circle.fill").frame(maxWidth: .infinity) }
          .buttonStyle(.borderedProminent).padding(.horizontal, 24)
        Text("Rising or falling is towards the top of the phone. For best accuracy, zero it once on a known level surface.")
          .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
        Spacer()
      }
      .padding(.top, 16)
      .clarityScreen()
      .navigationTitle("Slope")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", action: onClose) } }
      .onAppear { meter.start() }
      .onDisappear { meter.stop() }
    }
  }
}

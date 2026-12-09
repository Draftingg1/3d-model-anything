import ARKit
import CoreImage
import Foundation
import simd
import SwiftUI
import UIKit

// Clarity Site build 41: labels (what is what), tape on each labelled item, and the "Still needed" list.
// Saved as site/labels.json, site/labels/<id>.jpg and site/still_needed.json. Nothing older changes:
// equipment-type labels also add a normal equipment item, so the register, BoQ and PDF keep working.

// MARK: - Types

enum LabelType: String, Codable, CaseIterable, Identifiable {
  case slab = "Slab", hatch = "Hatch", wetWell = "Wet well", valveChamber = "Valve chamber"
  case pump = "Pump", motor = "Motor", valve = "Valve", fitting = "Fitting", pipe = "Pipe", flowMeter = "Flow meter"
  case mcc = "MCC", gantry = "Gantry", post = "Post", wall = "Wall", uStructure = "U-structure", trench = "Trench"
  case tank = "Tank", manhole = "Manhole", building = "Building", fence = "Fence", generator = "Generator"
  case cableTray = "Cable tray", ground = "Ground", other = "Other"

  var id: String { rawValue }

  /// the quick strip (two rows); the rest are under All…
  static let quick: [LabelType] = [.pump, .valve, .pipe, .mcc, .slab, .hatch, .wetWell, .wall, .gantry, .trench, .uStructure]

  var icon: String {
    switch self {
    case .slab: "square.stack.3d.down.forward"
    case .hatch: "square.grid.3x3.square"
    case .wetWell, .valveChamber, .manhole: "cylinder.split.1x2"
    case .pump: "fanblades"
    case .motor: "bolt.circle"
    case .valve: "slider.horizontal.below.square.filled.and.square"
    case .fitting: "point.topleft.down.to.point.bottomright.curvepath"
    case .pipe: "line.diagonal"
    case .flowMeter: "gauge.with.dots.needle.33percent"
    case .mcc: "rectangle.split.3x1"
    case .gantry: "rectangle.portrait.and.arrow.forward"
    case .post: "minus.rectangle.portrait"
    case .wall: "rectangle.split.2x1"
    case .uStructure: "u.square"
    case .trench: "rectangle.bottomhalf.inset.filled"
    case .tank: "cylinder"
    case .building: "building.2"
    case .fence: "square.split.diagonal"
    case .generator: "powerplug"
    case .cableTray: "line.3.horizontal"
    case .ground: "mountain.2"
    case .other: "questionmark.square"
    }
  }

  /// tag prefix for labels that aren't equipment
  var prefix: String {
    switch self {
    case .slab: "SL"
    case .hatch: "H"
    case .wetWell: "WW"
    case .valveChamber: "VC"
    case .gantry: "G"
    case .post: "PO"
    case .wall: "W"
    case .uStructure: "U"
    case .trench: "T"
    case .manhole: "MH"
    case .building: "B"
    case .fence: "F"
    case .ground: "GR"
    default: "X"
    }
  }

  /// labels of these types also make an equipment item (register, BoQ, nameplate rules)
  var equipment: EquipmentKind? {
    switch self {
    case .pump: .pump
    case .motor: .motor
    case .valve: .valve
    case .fitting: .fitting
    case .pipe: .pipe
    case .flowMeter: .flowMeter
    case .mcc: .panel
    case .tank: .tank
    case .gantry: .hoist
    case .generator: .generator
    case .cableTray: .cableTray
    default: nil
    }
  }

  /// tape fields (mm) for this type; keys as saved in labels.json
  var tapeFields: [String] {
    switch self {
    case .slab: ["length", "width", "height above ground"]
    case .hatch: ["length", "width", "depth"]
    case .wetWell, .valveChamber, .manhole: ["depth", "inside length", "inside width", "pipe centre height"]
    case .mcc: ["width", "depth", "height"]
    case .gantry: ["post size", "height to top of beam", "span", "beam size"]
    case .wall, .fence: ["thickness", "height"]
    case .uStructure: ["inside width", "wall thickness", "height"]
    case .trench: ["width", "depth"]
    case .pump: ["plinth length", "plinth width", "plinth height", "suction DN", "delivery DN"]
    case .valve, .pipe, .fitting, .flowMeter: ["DN"]
    case .tank: ["diameter", "height"]
    case .post: ["size", "height"]
    case .ground: ["slope start", "slope end", "rise"]
    default: []
    }
  }

  var needsNameplate: Bool { [.pump, .motor, .valve, .mcc, .flowMeter, .generator].contains(self) }

  /// "label wet well WW-2" → (.wetWell, "WW-2"); also "label the MCC"
  static func parse(_ text: String) -> (LabelType, String?)? {
    var t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    guard t.hasPrefix("label ") || t.hasPrefix("labeled ") || t.hasPrefix("labelled ") else { return nil }
    t = String(t.drop(while: { $0 != " " })).trimmingCharacters(in: .whitespaces)
    if t.hasPrefix("the ") { t = String(t.dropFirst(4)) }
    if t.hasPrefix("a ") { t = String(t.dropFirst(2)) }
    let aliases: [(String, LabelType)] = [
      ("wet well", .wetWell), ("wetwell", .wetWell), ("valve chamber", .valveChamber), ("flow meter", .flowMeter), ("flowmeter", .flowMeter),
      ("u structure", .uStructure), ("u-structure", .uStructure), ("channel", .uStructure), ("cable tray", .cableTray),
      ("kiosk", .mcc), ("mcc", .mcc), ("m c c", .mcc), ("panel", .mcc), ("hoist", .gantry), ("gantry", .gantry), ("beam", .gantry),
      ("cover", .hatch), ("hatch", .hatch), ("manhole", .manhole), ("slab", .slab), ("plinth", .slab), ("pump", .pump), ("motor", .motor),
      ("valve", .valve), ("fitting", .fitting), ("pipe", .pipe), ("post", .post), ("wall", .wall), ("trench", .trench), ("tank", .tank),
      ("building", .building), ("fence", .fence), ("gate", .fence), ("generator", .generator), ("ground", .ground), ("other", .other),
    ]
    for (word, type) in aliases where t.hasPrefix(word) {
      let rest = t.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
      return (type, rest.isEmpty ? nil : rest.uppercased())
    }
    return nil
  }
}

// MARK: - Saved label

struct SiteLabel: Codable, Identifiable, Equatable {
  var id: String
  var type: LabelType
  var tag: String
  var name: String = ""
  var zone: String?
  var session: String?
  /// the LiDAR hit at the cross, in the session's ARKit world (metres); in the zone frame for a lined-up walk
  var world: [Float]?
  var normal: [Float]?
  /// mm, by the type's field names
  var tape: [String: Double] = [:]
  /// fields swiped "Can't get"
  var cant: [String] = []
  var photos: [String] = []
  /// labels/<id>.jpg
  var snapshot: String?
  /// tap | voice | walk
  var src: String = "tap"
  var t: Date = Date()
  /// the equipment item this label made or links to
  var item: String?
  /// Ground: "level"
  var level: Bool?
  /// a walk label: true when the walk lined up with the zone's scans
  var linedUp: Bool?

  var title: String { name.isEmpty ? "\(type.rawValue) \(tag)" : "\(tag) \(name)" }

  /// tape fields still to do
  var missingTape: [String] {
    if level == true { return [] }
    return type.tapeFields.filter { tape[$0] == nil && !cant.contains($0) }
  }
}

enum SiteLabelsFile {
  static func url(_ houseURL: URL) -> URL { SiteIO.folder(houseURL).appendingPathComponent("labels.json") }

  static func load(_ houseURL: URL) -> [SiteLabel] {
    guard let d = try? Data(contentsOf: url(houseURL)) else { return [] }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return (try? dec.decode([SiteLabel].self, from: d)) ?? []
  }

  static func save(_ labels: [SiteLabel], _ houseURL: URL) throws {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    e.dateEncodingStrategy = .iso8601
    let u = url(houseURL)
    try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try e.encode(labels).write(to: u, options: .atomic)
  }
}

// MARK: - Labeler (scan screen and walk video)

/// what the cross points at: LiDAR hit, surface normal and a small camera picture
struct LabelAim {
  var world: SIMD3<Float>?
  var normal: SIMD3<Float>?
  var jpeg: Data?

  private static let ci = CIContext()

  static func now(_ session: ARSession) -> LabelAim? {
    guard let frame = session.currentFrame else { return nil }
    var a = LabelAim()
    let q = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
    if let hit = session.raycast(q).first {
      let m = hit.worldTransform
      a.world = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
      a.normal = simd_normalize(SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z))
    }
    // small upright snapshot (sensor is landscape)
    let img = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)
    let s = 800 / max(img.extent.width, img.extent.height)
    let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    if let space = CGColorSpace(name: CGColorSpace.sRGB) {
      a.jpeg = ci.jpegRepresentation(of: small, colorSpace: space, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.75])
    }
    return a
  }
}

@MainActor
final class Labeler: ObservableObject {
  let houseURL: URL
  let houseName: String
  var zone: String?
  var session: String?
  var src = "tap"
  var linedUp: Bool?
  /// "P-03 labelled" chip, ~2.5 s, with Undo
  @Published var chip: String?
  @Published var error: String?
  @Published var open = false
  @Published var showingAll = false
  private var lastID: String?
  private var chipTask: Task<Void, Never>?

  init(houseURL: URL, houseName: String, zone: String?, session: String?, src: String = "tap") {
    self.houseURL = houseURL
    self.houseName = houseName
    self.zone = zone
    self.session = session
    self.src = src
  }

  func label(_ type: LabelType, tag spoken: String? = nil, aim: LabelAim?, voice: Bool = false) {
    guard let aim else { show("No camera picture yet. Try again."); return }
    var labels = SiteLabelsFile.load(houseURL)
    let id = SiteIO.newID()
    var l = SiteLabel(id: id, type: type, tag: "")
    l.zone = zone
    l.session = session
    l.world = aim.world.map { [$0.x, $0.y, $0.z] }
    l.normal = aim.normal.map { [$0.x, $0.y, $0.z] }
    l.src = voice ? "voice" : src
    l.linedUp = linedUp
    if let jpeg = aim.jpeg {
      let rel = "labels/\(id).jpg"
      let u = SiteIO.folder(houseURL).appendingPathComponent(rel)
      do {
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: u, options: .atomic)
        l.snapshot = rel
      } catch {}
    }
    if let kind = type.equipment {
      let store = SiteStore.shared(houseURL: houseURL, fallbackName: houseName)
      store.reload()
      var item = EquipmentItem(id: SiteIO.newID(), tag: spoken ?? store.nextTag(kind), kind: kind)
      item.location = "Label \(type.rawValue)"
      store.upsert(item)
      l.item = item.id
      l.tag = item.tag
    } else {
      let used = labels.filter { $0.type == type }.compactMap { Int($0.tag.split(separator: "-").last ?? "") }
      l.tag = spoken ?? String(format: "%@-%02d", type.prefix, (used.max() ?? 0) + 1)
    }
    if type == .ground, let g = labels.firstIndex(where: { $0.type == .ground }) {
      // one Ground per site: move it
      labels[g].world = l.world; labels[g].zone = l.zone; labels[g].session = l.session
      l = labels[g]
    } else {
      labels.append(l)
    }
    do { try SiteLabelsFile.save(labels, houseURL) } catch { show("Label not saved: \(error.localizedDescription)"); return }
    lastID = l.id
    open = false
    show("\(l.tag) \(type.rawValue.lowercased()) labelled" + (aim.world == nil ? " (no LiDAR hit)" : ""))
  }

  func undo() {
    guard let id = lastID else { return }
    var labels = SiteLabelsFile.load(houseURL)
    if let l = labels.first(where: { $0.id == id }) {
      if let item = l.item {
        let store = SiteStore.shared(houseURL: houseURL, fallbackName: houseName)
        store.reload()
        if let it = store.site.items.first(where: { $0.id == item }) { store.delete(it) }
      }
      if let s = l.snapshot, SiteIO.isSafe(s) { try? FileManager.default.removeItem(at: SiteIO.folder(houseURL).appendingPathComponent(s)) }
      labels.removeAll { $0.id == id }
      try? SiteLabelsFile.save(labels, houseURL)
    }
    lastID = nil
    chipTask?.cancel()
    chip = nil
  }

  private func show(_ text: String) {
    chip = text
    chipTask?.cancel()
    chipTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 2_600_000_000)
      if !Task.isCancelled { self?.chip = nil; self?.lastID = nil }
    }
  }
}

// MARK: - Label strip (picker B: quick chips above the bottom bar)

struct LabelButton: View {
  @ObservedObject var labeler: Labeler
  var body: some View {
    Button { labeler.open.toggle() } label: {
      VStack(spacing: 2) {
        Image(systemName: "tag.fill").font(.title3.weight(.semibold))
        Text("Label").font(.caption2.weight(.bold))
      }
      .foregroundStyle(labeler.open ? Color.black : Color.white)
      .frame(width: 56, height: 52)
      .background(labeler.open ? Color.yellow : Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Label what the cross points at")
  }
}

struct LabelStrip: View {
  @ObservedObject var labeler: Labeler
  /// what the cross points at, read when a chip is tapped
  let aim: () -> LabelAim?

  var body: some View {
    VStack(spacing: 8) {
      if let c = labeler.chip {
        HStack(spacing: 10) {
          Image(systemName: "checkmark.circle.fill")
          Text(c).font(.subheadline.weight(.semibold)).lineLimit(1)
          Button("Undo") { labeler.undo() }.font(.subheadline.weight(.bold)).foregroundStyle(.white).underline()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Color.green.opacity(0.9), in: Capsule())
        .transition(.opacity)
      }
      if labeler.open {
        let rows = [Array(LabelType.quick.prefix(6)), Array(LabelType.quick.dropFirst(6))]
        VStack(spacing: 6) {
          ForEach(0..<2, id: \.self) { r in
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 6) {
                ForEach(rows[r]) { t in chip(t) }
                if r == 1 {
                  Button { labeler.showingAll = true } label: {
                    Text("All…").font(.subheadline.weight(.bold)).padding(.horizontal, 12).frame(height: 38)
                      .foregroundStyle(.black).background(Color.white, in: Capsule())
                  }.buttonStyle(.plain)
                }
              }.padding(.horizontal, 12)
            }
          }
        }
        .padding(.vertical, 8)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 8)
      }
    }
    .animation(.easeOut(duration: 0.15), value: labeler.chip)
    .animation(.easeOut(duration: 0.15), value: labeler.open)
    .sheet(isPresented: $labeler.showingAll) {
      NavigationStack {
        List(LabelType.allCases) { t in
          Button { labeler.showingAll = false; labeler.label(t, aim: aim()) } label: { Label(t.rawValue, systemImage: t.icon) }
        }
        .navigationTitle("Label as")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { labeler.showingAll = false } } }
      }
      .presentationDetents([.medium, .large])
    }
  }

  private func chip(_ t: LabelType) -> some View {
    Button { labeler.label(t, aim: aim()) } label: {
      HStack(spacing: 5) {
        Image(systemName: t.icon).font(.footnote)
        Text(t.rawValue).font(.subheadline.weight(.semibold))
      }
      .padding(.horizontal, 12).frame(height: 38)
      .foregroundStyle(.white)
      .background(Color.white.opacity(0.18), in: Capsule())
    }
    .buttonStyle(.plain)
  }
}

// MARK: - Tape on the label

struct LabelEditor: View {
  let houseURL: URL
  @State var label: SiteLabel
  var onSave: (() -> Void)?
  @Environment(\.dismiss) private var dismiss
  @State private var text: [String: String] = [:]

  var body: some View {
    Form {
      if let s = label.snapshot, let img = UIImage(contentsOfFile: SiteIO.folder(houseURL).appendingPathComponent(s).path) {
        Section { Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 220).frame(maxWidth: .infinity) }
      }
      Section("Label") {
        Picker("Type", selection: $label.type) { ForEach(LabelType.allCases) { Text($0.rawValue).tag($0) } }
        TextField("Tag", text: $label.tag).textInputAutocapitalization(.characters)
        TextField("Name (e.g. Delivery main)", text: $label.name)
      }
      if label.type == .ground {
        Section { Toggle("Ground is level", isOn: Binding(get: { label.level == true }, set: { label.level = $0 ? true : nil })) }
      }
      if !label.type.tapeFields.isEmpty && label.level != true {
        Section {
          ForEach(label.type.tapeFields, id: \.self) { f in
            HStack {
              Text(f.prefix(1).uppercased() + f.dropFirst())
              Spacer()
              if label.cant.contains(f) {
                Text("Can't get").foregroundStyle(.orange)
              } else {
                TextField(f.hasSuffix("DN") ? "DN" : "mm", text: Binding(get: { text[f] ?? "" }, set: { text[f] = $0 }))
                  .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 110)
              }
            }
            .swipeActions {
              if label.cant.contains(f) {
                Button("Undo") { label.cant.removeAll { $0 == f } }.tint(.gray)
              } else {
                Button("Can't get") { label.cant.append(f); text[f] = nil }.tint(.orange)
              }
            }
          }
        } header: { Text("Tape (mm)") } footer: { Text("Swipe a line left if you can't get it on site.") }
      }
      Section {
        Text("Labelled \(label.t.formatted(date: .abbreviated, time: .shortened)) · \(label.src)" + (label.world == nil ? " · no LiDAR point" : "")
             + (label.linedUp == false ? " · walk not lined up with the scans" : ""))
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    .navigationTitle(label.title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } } }
    .onAppear {
      for (k, v) in label.tape { text[k] = v == v.rounded() ? String(Int(v)) : String(v) }
    }
  }

  private func save() {
    var tape: [String: Double] = [:]
    for (k, v) in text {
      let s = v.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
      if let d = Double(s), !label.cant.contains(k) { tape[k] = d }
    }
    label.tape = tape
    var all = SiteLabelsFile.load(houseURL)
    if let i = all.firstIndex(where: { $0.id == label.id }) { all[i] = label } else { all.append(label) }
    try? SiteLabelsFile.save(all, houseURL)
    // keep the equipment item's tag in step
    if let id = label.item {
      let store = SiteStore.shared(houseURL: houseURL, fallbackName: "")
      store.reload()
      if var it = store.site.items.first(where: { $0.id == id }) {
        it.tag = label.tag
        if label.type == .pump {
          for (f, key) in [("suction DN", "Suction DN"), ("delivery DN", "Delivery DN")] { if let v = tape[f] { it.values[key] = String(Int(v)) } }
          if let l = tape["plinth length"], let w = tape["plinth width"] {
            it.values["Plinth (mm)"] = "\(Int(l)) × \(Int(w))" + (tape["plinth height"].map { " × \(Int($0))" } ?? "")
          }
        }
        if let dn = tape["DN"] { it.values["DN"] = String(Int(dn)) }
        store.upsert(it)
      }
    }
    onSave?()
    dismiss()
  }
}

// MARK: - Still needed

struct StillNeededLine: Codable, Identifiable, Equatable {
  var rule: Int
  /// label id, zone id or cluster key
  var item: String
  var text: String
  var status: String = "open"
  var reason: String?
  var t: Date = Date()
  var id: String { "\(rule)|\(item)" }
}

struct StillNeededFile: Codable {
  var lines: [StillNeededLine] = []

  static func url(_ houseURL: URL) -> URL { SiteIO.folder(houseURL).appendingPathComponent("still_needed.json") }

  static func load(_ houseURL: URL) -> [StillNeededLine] {
    guard let d = try? Data(contentsOf: url(houseURL)) else { return [] }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return (try? dec.decode([StillNeededLine].self, from: d)) ?? []
  }

  static func save(_ lines: [StillNeededLine], _ houseURL: URL) {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    e.dateEncodingStrategy = .iso8601
    try? FileManager.default.createDirectory(at: SiteIO.folder(houseURL), withIntermediateDirectories: true)
    try? e.encode(lines).write(to: url(houseURL), options: .atomic)
  }
}

enum StillNeeded {
  /// rules 1, 2, 3, 6, 7: quick (no meshes)
  static func quick(house: HouseProject, site: SiteFile, labels: [SiteLabel]) -> [StillNeededLine] {
    var out: [StillNeededLine] = []
    for l in labels {
      let miss = l.missingTape
      if [.hatch, .wetWell, .valveChamber, .manhole].contains(l.type), miss.contains("depth") {
        out.append(StillNeededLine(rule: 2, item: l.id, text: "\(l.title): depth, or scan down into it", t: l.t))
      }
      let rest = miss.filter { !([.hatch, .wetWell, .valveChamber, .manhole].contains(l.type) && $0 == "depth") }
      if !rest.isEmpty {
        out.append(StillNeededLine(rule: 1, item: l.id, text: "\(l.title): tape " + rest.joined(separator: ", "), t: l.t))
      }
      if l.type.needsNameplate, let id = l.item, let it = site.items.first(where: { $0.id == id }), it.photos.isEmpty {
        out.append(StillNeededLine(rule: 6, item: l.id, text: "\(l.title): nameplate photo", t: l.t))
      }
    }
    // 3: zones that never joined the others
    if house.zones.count > 1 {
      for z in house.zones where !z.aligned {
        out.append(StillNeededLine(rule: 3, item: z.id, text: "\(z.name) doesn't join the other areas. Walk between them once with Continue."))
      }
    }
    // 7: few scan photos around a labelled item
    var photosBySession: [String: [SIMD3<Float>]] = [:]
    for l in labels where l.src != "walk" {
      guard let sid = l.session, let w = l.world, w.count == 3 else { continue }
      if photosBySession[sid] == nil {
        if let s = house.sessions.first(where: { $0.id == sid }) {
          photosBySession[sid] = house.bundle(for: s).photos.compactMap { p in p.transform.count == 16 ? SIMD3(p.transform[12], p.transform[13], p.transform[14]) : nil }
        } else { photosBySession[sid] = [] }
      }
      let near = (photosBySession[sid] ?? []).filter { simd_distance($0, SIMD3(w[0], w[1], w[2])) < 2.5 }.count
      if near < 3 && !(photosBySession[sid] ?? []).isEmpty {
        out.append(StillNeededLine(rule: 7, item: l.id, text: "\(l.title): scan round it (only \(near) photo\(near == 1 ? "" : "s") near it)", t: l.t))
      }
    }
    return out
  }

  /// rules 4 and 5 from the scan meshes (seconds): call off main
  static func fromMeshes(house: HouseProject, labels: [SiteLabel]) -> [StillNeededLine] {
    var out: [StillNeededLine] = []
    // label points in the house frame
    var labelPts: [SIMD3<Float>] = []
    for l in labels where l.linedUp != false {
      guard let w = l.world, w.count == 3 else { continue }
      let p = SIMD4(w[0], w[1], w[2], 1)
      var m = matrix_identity_float4x4
      if let sid = l.session, let s = house.sessions.first(where: { $0.id == sid }) { m = house.toHouse(s) }
      else if let z = l.zone.flatMap({ house.zone($0) }) { m = simd_float4x4(columnMajor: z.toHouse) }
      let h = m * p
      labelPts.append(SIMD3(h.x, h.y, h.z))
    }
    var floorLevels: [Float] = []
    let cell: Float = 0.25
    for zone in house.zones {
      var cols: [SIMD2<Int32>: (lo: Float, hi: Float, n: Int)] = [:]
      var floorY: [Float] = []
      for s in house.placedSessionsInZone(zone.id) {
        let meshDir = house.bundle(for: s).file("mesh")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: meshDir.path)) ?? []).filter { $0.hasPrefix("room-") && $0.hasSuffix(".ply") && !$0.contains("fused") }.sorted()
        guard let newest = names.last, let mesh = try? PLYMesh.load(url: meshDir.appendingPathComponent(newest), transform: house.toHouse(s)) else { continue }
        let n = mesh.vertexCount
        let step = max(1, n / 300_000)
        var i = 0
        while i < n {
          let x = mesh.positions[i * 3], y = mesh.positions[i * 3 + 1], z = mesh.positions[i * 3 + 2]
          let ny = mesh.normals.count == mesh.positions.count ? mesh.normals[i * 3 + 1] : 0
          if ny > 0.92 { floorY.append(y) }
          let k = SIMD2(Int32((x / cell).rounded(.down)), Int32((z / cell).rounded(.down)))
          if let c = cols[k] { cols[k] = (min(c.lo, y), max(c.hi, y), c.n + 1) } else { cols[k] = (y, y, 1) }
          i += step
        }
      }
      guard !floorY.isEmpty else { continue }
      floorY.sort()
      let floor = floorY[floorY.count / 10]
      floorLevels.append(floor)
      // 5: columns standing > 0.5 m above the floor, grouped into blobs
      var tall = Set(cols.filter { $0.value.n >= 4 && $0.value.hi - floor > 0.5 && $0.value.lo - floor < 0.3 && $0.value.hi - floor < 3.0 }.keys)
      while let start = tall.first {
        var blob = [start], queue = [start]
        tall.remove(start)
        while let c = queue.popLast() {
          for d in [SIMD2<Int32>(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1)] {
            let nb = c &+ d
            if tall.remove(nb) != nil { blob.append(nb); queue.append(nb) }
          }
        }
        let area = Float(blob.count) * cell * cell
        guard area >= 0.3, area <= 12 else { continue } // walls of a room make long blobs: those are skipped by size
        let cx = blob.map { (Float($0.x) + 0.5) * cell }.reduce(0, +) / Float(blob.count)
        let cz = blob.map { (Float($0.y) + 0.5) * cell }.reduce(0, +) / Float(blob.count)
        let hi = blob.compactMap { cols[$0]?.hi }.max() ?? floor
        let centre = SIMD3(cx, hi, cz)
        if labelPts.contains(where: { simd_distance(SIMD2($0.x, $0.z), SIMD2(cx, cz)) < 1.0 + sqrt(area) / 2 }) { continue }
        out.append(StillNeededLine(rule: 5, item: String(format: "%@:%.1f,%.1f", zone.id, centre.x, centre.z),
                                   text: String(format: "What is this? Something %.1f m high, %.1f m² in %@ (%.1f, %.1f m). Label it.", hi - floor, area, zone.name, cx, cz)))
      }
    }
    // 4: ground not level and no Ground item
    if let lo = floorLevels.min(), let hi = floorLevels.max(), hi - lo > 0.3, !labels.contains(where: { $0.type == .ground }) {
      out.append(StillNeededLine(rule: 4, item: "ground", text: String(format: "Ground slopes (%.0f mm between areas): label Ground and tape start, end and rise", (hi - lo) * 1000)))
    }
    return out
  }

  /// merge the new findings with what's saved: skipped stay skipped, gone ones become done
  static func merge(old: [StillNeededLine], now: [StillNeededLine], meshRulesRun: Bool) -> [StillNeededLine] {
    var out: [StillNeededLine] = []
    let nowIDs = Set(now.map(\.id))
    for var n in now {
      if let o = old.first(where: { $0.id == n.id }) {
        n.t = o.t
        if o.status == "skipped" { n.status = "skipped"; n.reason = o.reason }
      }
      out.append(n)
    }
    for var o in old where !nowIDs.contains(o.id) {
      // mesh rules only count as done when they were run this time
      if !meshRulesRun && [4, 5].contains(o.rule) { out.append(o); continue }
      if o.status == "open" { o.status = "done" }
      if o.status != "done" || out.count < 400 { out.append(o) }
    }
    return out.sorted { $0.t > $1.t }
  }

  /// open lines for the Send badge (quick rules now + saved mesh findings)
  @MainActor static func openCount(house: HouseProject, site: SiteFile) -> Int {
    let labels = SiteLabelsFile.load(house.url)
    let lines = merge(old: StillNeededFile.load(house.url), now: quick(house: house, site: site, labels: labels), meshRulesRun: false)
    return lines.filter { $0.status == "open" }.count
  }
}

struct StillNeededScreen: View {
  let house: HouseProject
  @ObservedObject var store: SiteStore
  @State private var lines: [StillNeededLine] = []
  @State private var labels: [SiteLabel] = []
  @State private var checking = false
  @State private var editing: SiteLabel?
  @State private var showDone = false

  var body: some View {
    List {
      if checking {
        HStack { ProgressView(); Text("Checking the scans for big unlabelled things…").font(.footnote).foregroundStyle(.secondary) }
      }
      let open = lines.filter { $0.status == "open" }
      if open.isEmpty && !checking {
        Label("Nothing still needed", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
      }
      Section {
        ForEach(open) { l in row(l) }
      } footer: {
        Text("Newest first. Tap to open the item. Swipe left if it isn't on site or you can't get it: the office sees why it was left.")
      }
      let skipped = lines.filter { $0.status == "skipped" }
      if !skipped.isEmpty {
        Section("Left on purpose") {
          ForEach(skipped) { l in
            VStack(alignment: .leading) {
              Text(l.text).foregroundStyle(.secondary)
              Text(l.reason ?? "").font(.caption).foregroundStyle(.orange)
            }
            .swipeActions { Button("Reopen") { set(l, "open", nil) }.tint(.blue) }
          }
        }
      }
      let done = lines.filter { $0.status == "done" }
      if !done.isEmpty {
        Section {
          DisclosureGroup("Done (\(done.count))", isExpanded: $showDone) {
            ForEach(done) { l in Text(l.text).font(.footnote).foregroundStyle(.secondary).strikethrough() }
          }
        }
      }
      if !labels.isEmpty {
        Section("Labels (\(labels.count))") {
          ForEach(labels.sorted { $0.t > $1.t }) { l in
            Button { editing = l } label: {
              HStack {
                Image(systemName: l.type.icon).frame(width: 24)
                VStack(alignment: .leading) {
                  Text(l.title).foregroundStyle(Fieldwork.ink)
                  Text(l.missingTape.isEmpty ? "Tape done" : "Tape: " + l.missingTape.joined(separator: ", "))
                    .font(.caption).foregroundStyle(l.missingTape.isEmpty ? Color.green : Color.orange)
                }
              }
            }
            .swipeActions { Button("Delete", role: .destructive) { deleteLabel(l) } }
          }
        }
      }
    }
    .navigationTitle("Still needed")
    .navigationBarTitleDisplayMode(.inline)
    .sheet(item: $editing) { l in
      NavigationStack { LabelEditor(houseURL: house.url, label: l) { refresh(meshes: false) } }
    }
    .refreshable { refresh(meshes: true) }
    .onAppear { refresh(meshes: true) }
  }

  private func row(_ l: StillNeededLine) -> some View {
    Button {
      if let lab = labels.first(where: { $0.id == l.item }) { editing = lab }
    } label: {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: icon(l.rule)).foregroundStyle(.orange).frame(width: 22)
        if let lab = labels.first(where: { $0.id == l.item }), let s = lab.snapshot,
           let img = UIImage(contentsOfFile: SiteIO.folder(house.url).appendingPathComponent(s).path) {
          Image(uiImage: img).resizable().scaledToFill().frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 6))
        }
        Text(l.text).foregroundStyle(Fieldwork.ink).frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .swipeActions {
      Button("Not on site") { set(l, "skipped", "Not on site") }.tint(.gray)
      Button("Can't get it") { set(l, "skipped", "Can't get it") }.tint(.orange)
    }
  }

  private func icon(_ rule: Int) -> String {
    switch rule {
    case 1: "ruler"
    case 2: "arrow.down.to.line"
    case 3: "point.3.connected.trianglepath.dotted"
    case 4: "mountain.2"
    case 5: "questionmark.square.dashed"
    case 6: "camera"
    default: "viewfinder"
    }
  }

  private func set(_ l: StillNeededLine, _ status: String, _ reason: String?) {
    guard let i = lines.firstIndex(where: { $0.id == l.id }) else { return }
    lines[i].status = status
    lines[i].reason = reason
    StillNeededFile.save(lines, house.url)
  }

  private func deleteLabel(_ l: SiteLabel) {
    var all = SiteLabelsFile.load(house.url)
    all.removeAll { $0.id == l.id }
    try? SiteLabelsFile.save(all, house.url)
    if let s = l.snapshot, SiteIO.isSafe(s) { try? FileManager.default.removeItem(at: SiteIO.folder(house.url).appendingPathComponent(s)) }
    refresh(meshes: false)
  }

  private func refresh(meshes: Bool) {
    store.reload()
    labels = SiteLabelsFile.load(house.url)
    let quick = StillNeeded.quick(house: house, site: store.site, labels: labels)
    lines = StillNeeded.merge(old: StillNeededFile.load(house.url), now: quick, meshRulesRun: false)
    StillNeededFile.save(lines, house.url)
    guard meshes, !checking else { return }
    checking = true
    let h = house, labs = labels
    Task {
      let heavy = await Task.detached(priority: .userInitiated) { StillNeeded.fromMeshes(house: h, labels: labs) }.value
      lines = StillNeeded.merge(old: StillNeededFile.load(h.url), now: quick + heavy, meshRulesRun: true)
      StillNeededFile.save(lines, h.url)
      checking = false
    }
  }
}

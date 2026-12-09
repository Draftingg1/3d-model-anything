import ARKit
import CoreLocation
import CoreMotion
import MapKit
import SceneKit
import SwiftUI
import UIKit

// Build 39 (Brendan, 9 Dec 2026):
// - Site location: station and gate GPS pins, directions, access notes (Report tab)
// - Readings: gauge pressures, hours, currents, meter totals per item, with a photo (Equipment tab)
// - Measure with phone: LiDAR tape (chain of lengths), height to floor, square to level/plumb (Measure tab)
// - Pipe run: tap start, bends, valves, tees and ends; lengths and fitting counts go into the draft BoQ (Measure tab)

// MARK: - Data (all optional in SiteFile, so older sites still open)

struct GeoPin: Codable, Equatable {
  var lat: Double
  var lon: Double
  /// horizontal accuracy (m)
  var accuracy: Double
  var date: Date = Date()
  var text: String { String(format: "%.6f, %.6f", lat, lon) }
  var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}

struct SiteLocation: Codable, Equatable {
  var station: GeoPin? = nil
  var gate: GeoPin? = nil
  var access: String = ""
}

struct ReadingSet: Codable, Identifiable, Equatable {
  var id: String
  var date: Date = Date()
  var itemID: String
  var tag: String
  var values: [String: String] = [:]
  /// site/readings/<id>.jpg (the gauge or meter)
  var photo: String? = nil
  var note: String = ""
}

struct PhoneMeasure: Codable, Identifiable, Equatable {
  var id: String
  var date: Date = Date()
  var title: String
  /// "tape" or "height"
  var mode: String
  /// each length (mm); one value for a height
  var lengths: [Double]
  /// site/measures/<id>.jpg
  var photo: String? = nil
  var total: Double { lengths.reduce(0, +) }
}

enum PipePointKind: String, Codable, CaseIterable {
  case start, bend, valve, tee, flange
  var title: String {
    switch self {
    case .start: return "Start"
    case .bend: return "Bend"
    case .valve: return "Valve"
    case .tee: return "Tee"
    case .flange: return "Flange / end"
    }
  }
}

struct PipeRun: Codable, Identifiable, Equatable {
  var id: String
  var date: Date = Date()
  var title: String
  var dn: String
  var material: String = ""
  var kinds: [PipePointKind]
  /// world points (m), same order as kinds
  var points: [[Float]]
  /// segment lengths (mm), centreline to centreline
  var lengths: [Double]
  var photo: String? = nil
  var totalM: Double { lengths.reduce(0, +) / 1000 }
  func count(_ k: PipePointKind) -> Int { kinds.filter { $0 == k }.count }
}

extension SiteIO {
  static func isSafeExtra(_ p: String) -> Bool {
    (p.hasPrefix("readings/") || p.hasPrefix("measures/")) && !p.contains("..")
  }

  /// saves a JPEG into site/<dir>/<id>.jpg and returns the relative path
  static func saveJPEG(_ img: UIImage, dir: String, id: String, siteFolder: URL) -> String? {
    let d = siteFolder.appendingPathComponent(dir, isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    guard let data = img.resized(maxEdge: 1600).jpegData(compressionQuality: 0.8) else { return nil }
    let rel = "\(dir)/\(id).jpg"
    do { try data.write(to: siteFolder.appendingPathComponent(rel), options: .atomic) } catch { return nil }
    return rel
  }
}

func mmText(_ mm: Double) -> String {
  let f = NumberFormatter()
  f.numberStyle = .decimal
  f.groupingSeparator = " "
  f.maximumFractionDigits = 0
  return (f.string(from: NSNumber(value: mm.rounded())) ?? String(Int(mm.rounded()))) + " mm"
}

// MARK: - Site location (Report tab)

@MainActor
final class OneShotLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
  private let manager = CLLocationManager()
  private var done: ((CLLocation?) -> Void)?
  @Published var busy = false

  override init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyBest
  }

  func request(_ completion: @escaping (CLLocation?) -> Void) {
    done = completion
    busy = true
    switch manager.authorizationStatus {
    case .notDetermined: manager.requestWhenInUseAuthorization()
    case .denied, .restricted: finish(nil)
    default: manager.requestLocation()
    }
  }

  private func finish(_ l: CLLocation?) {
    busy = false
    let d = done
    done = nil
    d?(l)
  }

  nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
    let s = m.authorizationStatus
    Task { @MainActor in
      guard self.done != nil else { return }
      if s == .authorizedWhenInUse || s == .authorizedAlways { self.manager.requestLocation() }
      else if s == .denied || s == .restricted { self.finish(nil) }
    }
  }

  nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    let l = locations.last
    Task { @MainActor in self.finish(l) }
  }

  nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
    Task { @MainActor in self.finish(nil) }
  }
}

struct SiteLocationSection: View {
  @ObservedObject var store: SiteStore
  @StateObject private var gps = OneShotLocation()

  private var loc: SiteLocation { store.site.location ?? SiteLocation() }

  var body: some View {
    Section {
      if loc.station != nil || loc.gate != nil {
        Map(initialPosition: .region(MKCoordinateRegion(center: (loc.station ?? loc.gate)!.coordinate, latitudinalMeters: 700, longitudinalMeters: 700))) {
          if let s = loc.station { Marker("Station", systemImage: "drop.fill", coordinate: s.coordinate).tint(.blue) }
          if let g = loc.gate { Marker("Gate", systemImage: "door.left.hand.open", coordinate: g.coordinate).tint(.green) }
        }
        .mapStyle(.hybrid)
        .frame(height: 170)
        .listRowInsets(EdgeInsets())
        .id("\(loc.station?.text ?? "")|\(loc.gate?.text ?? "")")
      }
      pinRow("Station", loc.station, "drop.fill") { set(station: $0) }
      pinRow("Gate", loc.gate, "door.left.hand.open") { set(gate: $0) }
      if let target = loc.station ?? loc.gate {
        Menu {
          Button("Apple Maps") { open("http://maps.apple.com/?daddr=\(target.lat),\(target.lon)") }
          Button("Google Maps") { open("https://www.google.com/maps/dir/?api=1&destination=\(target.lat),\(target.lon)") }
          Button("Copy coordinates") { UIPasteboard.general.string = target.text }
        } label: { Label("Directions", systemImage: "arrow.triangle.turn.up.right.diamond") }
      }
      TextField("Access notes (keys, gate code, 4x4 after rain)", text: Binding(
        get: { loc.access },
        set: { var l = loc; l.access = $0; store.site.location = l }
      ), axis: .vertical)
      .onSubmit { store.save() }
    } header: { Text("Site location") } footer: {
      Text("Stand at the station (or the gate) and tap Pin. Coordinates go on the register PDF. Saved when you leave the field.")
    }
    .onDisappear { store.save() }
  }

  private func pinRow(_ name: String, _ pin: GeoPin?, _ icon: String, _ save: @escaping (GeoPin) -> Void) -> some View {
    HStack {
      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text(name).font(.subheadline.weight(.semibold))
          Text(pin.map { "\($0.text) · ±\(Int($0.accuracy.rounded())) m" } ?? "Not pinned").font(.caption).foregroundStyle(Fieldwork.secondary)
        }
      } icon: { Image(systemName: icon) }
      Spacer()
      Button(gps.busy ? "…" : (pin == nil ? "Pin here" : "Pin again")) {
        gps.request { l in
          guard let l else { store.error = "No GPS position. Check that Location is allowed for Clarity Site in Settings, and try outside."; return }
          save(GeoPin(lat: l.coordinate.latitude, lon: l.coordinate.longitude, accuracy: l.horizontalAccuracy))
        }
      }
      .buttonStyle(.bordered).disabled(gps.busy)
    }
  }

  private func set(station: GeoPin? = nil, gate: GeoPin? = nil) {
    var l = loc
    if let station { l.station = station }
    if let gate { l.gate = gate }
    store.site.location = l
    store.save()
  }

  private func open(_ s: String) { if let u = URL(string: s) { UIApplication.shared.open(u) } }
}

// MARK: - Readings (Equipment tab)

enum Readings {
  static func fields(_ kind: EquipmentKind) -> [String] {
    switch kind {
    case .pump: return ["Suction (bar)", "Delivery (bar)", "Hours (h)", "Running? (yes/no)", "Vibration (mm/s)"]
    case .motor: return ["Current L1 (A)", "Current L2 (A)", "Current L3 (A)", "Voltage (V)", "Hours (h)", "Vibration (mm/s)"]
    case .flowMeter: return ["Total (m³)", "Flow (l/s)"]
    case .gauge: return ["Pressure (bar)"]
    case .panel: return ["Voltage L1-L2 (V)", "Voltage L2-L3 (V)", "Voltage L3-L1 (V)"]
    case .generator: return ["Hours (h)", "Fuel (%)"]
    default: return []
    }
  }

  static func summary(_ r: ReadingSet, _ kind: EquipmentKind) -> String {
    fields(kind).compactMap { f in
      let v = (r.values[f] ?? "").trimmingCharacters(in: .whitespaces)
      guard !v.isEmpty else { return nil }
      let short = f.replacingOccurrences(of: " (", with: " ").replacingOccurrences(of: ")", with: "")
      return "\(short): \(v)"
    }.joined(separator: " · ")
  }

  /// one row per reading set: date, tag, item, then every field
  static func csv(_ site: SiteFile) -> String? {
    let list = (site.readings ?? []).sorted { $0.date < $1.date }
    guard !list.isEmpty else { return nil }
    let keys = Array(Set(list.flatMap { $0.values.keys })).sorted()
    func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    var out = (["Date", "Tag", "Item"] + keys + ["Note", "Photo"]).map(q).joined(separator: ",") + "\n"
    for r in list {
      let item = site.items.first { $0.id == r.itemID }
      let row = [r.date.formatted(.iso8601), r.tag, item?.kind.title ?? ""] + keys.map { r.values[$0] ?? "" } + [r.note, r.photo ?? ""]
      out += row.map(q).joined(separator: ",") + "\n"
    }
    return out
  }
}

struct ReadingsSection: View {
  @ObservedObject var store: SiteStore
  @State private var editing: EquipmentItem?

  private var readable: [EquipmentItem] {
    store.site.items.filter { !Readings.fields($0.kind).isEmpty }
      .sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }
  }

  var body: some View {
    Section {
      if readable.isEmpty {
        Text("Add pumps, motors, flow meters, gauges or panels first, then take their readings here.")
          .font(.caption).foregroundStyle(Fieldwork.secondary)
      }
      ForEach(readable) { item in
        let last = (store.site.readings ?? []).filter { $0.itemID == item.id }.max { $0.date < $1.date }
        Button { editing = item } label: {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text("\(item.tag) · \(item.kind.title)").font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
              Text(last.map { Readings.summary($0, item.kind) + " · " + $0.date.formatted(date: .abbreviated, time: .shortened) } ?? "No readings yet")
                .font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(2)
            }
            Spacer()
            Image(systemName: last == nil ? "plus.circle" : "gauge.with.dots.needle.67percent").foregroundStyle(Fieldwork.blue)
          }
        }.buttonStyle(.plain)
      }
    } header: { Text("Take readings") } footer: {
      Text("Each set is dated, so visits can be compared. Readings go to the office as a CSV in 07 SITE.")
    }
    .sheet(item: $editing) { item in
      ReadingSheet(store: store, item: item) { editing = nil }
    }
  }
}

struct ReadingSheet: View {
  @ObservedObject var store: SiteStore
  let item: EquipmentItem
  var onDone: () -> Void
  @State private var values: [String: String] = [:]
  @State private var note = ""
  @State private var photo: UIImage?
  @State private var camera = false
  @State private var vibrating = false
  @State private var viewing: PhotoRef?

  private var history: [ReadingSet] {
    (store.site.readings ?? []).filter { $0.itemID == item.id }.sorted { $0.date > $1.date }
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("\(item.tag) · \(item.kind.title) · now") {
          ForEach(Readings.fields(item.kind), id: \.self) { f in
            HStack {
              Text(f).foregroundStyle(Fieldwork.secondary)
              Spacer()
              TextField("—", text: Binding(get: { values[f] ?? "" }, set: { values[f] = $0 }))
                .multilineTextAlignment(.trailing)
                .keyboardType(f.contains("yes/no") ? .default : .decimalPad)
                .frame(maxWidth: 140)
            }
          }
          TextField("Note (e.g. gauge needle sticks)", text: $note, axis: .vertical)
          if Readings.fields(item.kind).contains("Vibration (mm/s)") {
            Button { vibrating = true } label: {
              Label("Measure vibration with the phone", systemImage: "waveform.path.ecg")
            }
          }
        }
        Section {
          if let photo {
            Image(uiImage: photo).resizable().scaledToFit().frame(maxHeight: 220)
          }
          Button { camera = true } label: {
            Label(photo == nil ? "Photo of the gauge / meter" : "Retake photo", systemImage: "camera")
          }.disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
        }
        if !history.isEmpty {
          Section("Earlier") {
            ForEach(history) { r in
              Button {
                if let p = r.photo, SiteIO.isSafeExtra(p) {
                  viewing = PhotoRef(url: store.folder.appendingPathComponent(p), title: "\(item.tag) " + r.date.formatted(date: .abbreviated, time: .shortened))
                }
              } label: {
                HStack {
                  VStack(alignment: .leading, spacing: 2) {
                    Text(r.date.formatted(date: .abbreviated, time: .shortened)).font(.caption.weight(.semibold))
                    Text(Readings.summary(r, item.kind) + (r.note.isEmpty ? "" : " · " + r.note)).font(.caption).foregroundStyle(Fieldwork.secondary)
                  }
                  Spacer()
                  if r.photo != nil { Image(systemName: "photo").foregroundStyle(Fieldwork.blue) }
                }
              }.buttonStyle(.plain)
              .swipeActions {
                Button("Delete", role: .destructive) { delete(r) }
              }
            }
          }
        }
      }
      .navigationTitle("Readings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onDone() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save() }
            .disabled(values.values.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } && photo == nil)
        }
      }
      .fullScreenCover(isPresented: $camera) {
        PlainCamera { img in
          camera = false
          if let img { photo = img }
        }.ignoresSafeArea()
      }
      .fullScreenCover(item: $viewing) { v in
        PhotoViewer(url: v.url, title: v.title) { viewing = nil }
      }
      .sheet(isPresented: $vibrating) {
        VibrationSheet { mmps, text in
          values["Vibration (mm/s)"] = String(format: "%.1f", mmps)
          note = note.isEmpty ? text : note + "; " + text
          vibrating = false
        } onCancel: { vibrating = false }
        .presentationDetents([.medium, .large])
      }
    }
  }

  private func save() {
    store.reload()
    let id = SiteIO.newID()
    var r = ReadingSet(id: id, itemID: item.id, tag: item.tag)
    r.values = values.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
    r.note = note
    if let photo { r.photo = SiteIO.saveJPEG(photo, dir: "readings", id: id, siteFolder: store.folder) }
    var l = store.site.readings ?? []
    l.append(r)
    store.site.readings = l
    store.save()
    onDone()
  }

  private func delete(_ r: ReadingSet) {
    store.reload()
    if let p = r.photo, SiteIO.isSafeExtra(p) { try? FileManager.default.removeItem(at: store.folder.appendingPathComponent(p)) }
    store.site.readings = (store.site.readings ?? []).filter { $0.id != r.id }
    store.save()
  }
}

// MARK: - Measure with phone (AR)

enum PhoneMeasureMode: String, Identifiable {
  case tape, height, pipe, flange
  var id: String { rawValue }
  var title: String {
    switch self {
    case .tape: return "Measure with phone"
    case .height: return "Height to floor"
    case .pipe: return "Pipe run"
    case .flange: return "Flange size"
    }
  }
}

@MainActor
final class PhoneMeasureModel: NSObject, ObservableObject {
  let view = ARSCNView(frame: .zero)
  let mode: PhoneMeasureMode
  @Published var points: [SIMD3<Float>] = []
  @Published var kinds: [PipePointKind] = []
  @Published var aim: SIMD3<Float>?
  /// last point → crosshair (mm), live
  @Published var live: Double?
  @Published var height: Double?
  @Published var square = true
  @Published var status = "Move the phone slowly so it can see the surfaces"
  private var timer: Timer?
  private let root = SCNNode()

  init(mode: PhoneMeasureMode) {
    self.mode = mode
    super.init()
  }

  func start() {
    let c = ARWorldTrackingConfiguration()
    c.planeDetection = [.horizontal, .vertical]
    if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) { c.sceneReconstruction = .mesh }
    if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics.insert(.sceneDepth) }
    view.automaticallyUpdatesLighting = true
    if root.parent == nil { view.scene.rootNode.addChildNode(root) }
    view.session.run(c, options: [.resetTracking, .removeExistingAnchors])
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.tick() }
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    view.session.pause()
  }

  private func hit() -> SIMD3<Float>? {
    let c = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    guard let q = view.raycastQuery(from: c, allowing: .estimatedPlane, alignment: .any),
          let h = view.session.raycast(q).first else { return nil }
    let t = h.worldTransform.columns.3
    return SIMD3(t.x, t.y, t.z)
  }

  /// "square": make the length level (horizontal) or plumb (vertical), whichever it's closer to
  private func snapped(_ p: SIMD3<Float>, from a: SIMD3<Float>) -> SIMD3<Float> {
    guard square else { return p }
    let d = p - a
    let flat = (d.x * d.x + d.z * d.z).squareRoot()
    return abs(d.y) > flat ? SIMD3(a.x, p.y, a.z) : SIMD3(p.x, a.y, p.z)
  }

  private func tick() {
    aim = hit()
    if let f = view.session.currentFrame {
      switch f.camera.trackingState {
      case .normal: status = aim == nil ? "Aim the crosshair at a surface" : ""
      case .limited: status = "Move the phone slowly so it can see the surfaces"
      case .notAvailable: status = "Starting…"
      }
    }
    if mode == .tape || mode == .pipe, let last = points.last, let a = aim {
      live = Double(simd_distance(last, snapped(a, from: last))) * 1000
    } else { live = nil }
    redraw()
  }

  func add(_ kind: PipePointKind = .start) {
    guard var p = aim else { status = "Aim the crosshair at a surface first"; return }
    if mode == .flange {
      guard points.count < 6 else { return }
      points.append(p)
      kinds.append(.start)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      redraw()
      return
    }
    if let last = points.last { p = snapped(p, from: last) }
    if mode == .height {
      points = [p]
      kinds = [kind]
      height = floorHeight(p)
      if height == nil { status = "Floor not found: aim at the floor for a moment, then try again" }
    } else {
      points.append(p)
      kinds.append(points.count == 1 && mode == .pipe ? .start : kind)
    }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    redraw()
  }

  func undo() {
    guard !points.isEmpty else { return }
    points.removeLast()
    kinds.removeLast()
    if mode == .height { height = nil }
    redraw()
  }

  /// point height above the floor (mm): straight down onto a horizontal plane, else the lowest floor plane
  private func floorHeight(_ p: SIMD3<Float>) -> Double? {
    let q = ARRaycastQuery(origin: p - SIMD3(0, 0.03, 0), direction: SIMD3(0, -1, 0), allowing: .existingPlaneInfinite, alignment: .horizontal)
    if let h = view.session.raycast(q).first {
      return Double(p.y - h.worldTransform.columns.3.y) * 1000
    }
    let planes = (view.session.currentFrame?.anchors ?? []).compactMap { $0 as? ARPlaneAnchor }
      .filter { $0.alignment == .horizontal && $0.transform.columns.3.y < p.y - 0.03 }
    let floor = planes.first { if case .floor = $0.classification { return true } else { return false } } ?? planes.min { $0.transform.columns.3.y < $1.transform.columns.3.y }
    guard let floor else { return nil }
    return Double(p.y - floor.transform.columns.3.y) * 1000
  }

  /// diameter (mm) of the circle through three points
  static func circle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Double? {
    let ab = simd_distance(a, b), bc = simd_distance(b, c), ca = simd_distance(c, a)
    let area2 = simd_length(simd_cross(b - a, c - a))
    guard area2 > 1e-6 else { return nil }
    return Double(ab * bc * ca / area2) * 1000
  }

  /// flange: outside diameter from the first 3 taps (on the rim), bolt circle from the next 3 (bolt centres)
  var flangeOD: Double? { points.count >= 3 ? Self.circle(points[0], points[1], points[2]) : nil }
  var flangePCD: Double? { points.count >= 6 ? Self.circle(points[3], points[4], points[5]) : nil }

  var lengths: [Double] {
    guard mode != .flange, points.count > 1 else { return [] }
    return (1..<points.count).map { Double(simd_distance(points[$0 - 1], points[$0])) * 1000 }
  }

  func snapshot() -> UIImage { view.snapshot() }

  // MARK: drawing

  private func color(_ k: PipePointKind) -> UIColor {
    switch k {
    case .start, .flange: return .white
    case .bend: return .systemYellow
    case .valve: return .systemBlue
    case .tee: return .systemGreen
    }
  }

  private func redraw() {
    root.childNodes.forEach { $0.removeFromParentNode() }
    for (i, p) in points.enumerated() {
      let s = SCNNode(geometry: SCNSphere(radius: 0.008))
      s.geometry?.firstMaterial?.diffuse.contents = mode == .pipe ? color(kinds[i]) : (mode == .flange && i >= 3 ? UIColor.systemBlue : UIColor.systemYellow)
      s.geometry?.firstMaterial?.lightingModel = .constant
      s.simdPosition = p
      root.addChildNode(s)
      if i > 0 && mode != .flange { root.addChildNode(line(points[i - 1], p, .systemYellow)) }
    }
    if mode == .tape || mode == .pipe, let last = points.last, let a = aim {
      root.addChildNode(line(last, snapped(a, from: last), UIColor.white.withAlphaComponent(0.8)))
    }
    if mode == .height, let p = points.first, let h = height {
      root.addChildNode(line(p, p - SIMD3(0, Float(h / 1000), 0), .systemYellow))
    }
  }

  private func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: UIColor) -> SCNNode {
    let len = simd_distance(a, b)
    let cyl = SCNCylinder(radius: 0.003, height: CGFloat(max(len, 0.0001)))
    cyl.firstMaterial?.diffuse.contents = c
    cyl.firstMaterial?.lightingModel = .constant
    let n = SCNNode(geometry: cyl)
    n.simdPosition = (a + b) / 2
    if len > 0.0001 {
      n.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: simd_normalize(b - a))
    }
    return n
  }
}

struct ARMeasureView: UIViewRepresentable {
  let model: PhoneMeasureModel
  func makeUIView(context: Context) -> ARSCNView { model.view }
  func updateUIView(_ v: ARSCNView, context: Context) {}
}

struct PhoneMeasureScreen: View {
  @ObservedObject var store: SiteStore
  let mode: PhoneMeasureMode
  var onClose: () -> Void
  @StateObject private var model: PhoneMeasureModel
  @State private var naming = false
  @State private var title = ""
  @State private var dn = ""
  @State private var material = ""
  @State private var bolts = 8

  init(store: SiteStore, mode: PhoneMeasureMode, onClose: @escaping () -> Void) {
    self.store = store
    self.mode = mode
    self.onClose = onClose
    _model = StateObject(wrappedValue: PhoneMeasureModel(mode: mode))
  }

  private var canSave: Bool {
    switch mode {
    case .height: return model.height != nil
    case .flange: return model.flangeOD != nil
    default: return model.points.count > 1
    }
  }

  var body: some View {
    ZStack {
      ARMeasureView(model: model).ignoresSafeArea()
      Circle().strokeBorder(.white, lineWidth: 2).frame(width: 34, height: 34)
        .overlay(Circle().fill(model.aim == nil ? Color.red : Color.yellow).frame(width: 6, height: 6))
        .allowsHitTesting(false)
      VStack(spacing: 10) {
        HStack {
          Button { model.stop(); onClose() } label: {
            Image(systemName: "xmark").font(.headline).padding(12).background(.black.opacity(0.55), in: Circle())
          }.foregroundStyle(.white)
          Spacer()
          if mode == .tape || mode == .pipe {
            Toggle("Square", isOn: $model.square).toggleStyle(.button).tint(.yellow)
              .padding(6).background(.black.opacity(0.55), in: Capsule())
          }
        }
        readout
        if !model.status.isEmpty {
          Text(model.status).font(.footnote.weight(.semibold)).foregroundStyle(.white)
            .padding(8).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        }
        Spacer()
        controls
      }
      .padding(16)
    }
    .onAppear { model.start() }
    .onDisappear { model.stop() }
    .alert(mode == .pipe ? "Name this pipe run" : "What did you measure?", isPresented: $naming) {
      TextField(mode == .pipe ? "e.g. Delivery manifold" : "e.g. Pump room width", text: $title)
      if mode == .pipe {
        TextField("DN (e.g. 150)", text: $dn).keyboardType(.numberPad)
        TextField("Material (steel, PVC, HDPE)", text: $material)
      }
      Button("Save") { save() }
      Button("Cancel", role: .cancel) {}
    }
  }

  @ViewBuilder private var readout: some View {
    VStack(spacing: 4) {
      switch mode {
      case .height:
        Text(model.height.map(mmText) ?? "Aim at the point, tap Measure").font(.title2.weight(.bold).monospacedDigit())
        Text("Height above the floor").font(.caption)
      case .flange:
        let n = model.points.count
        Text(n < 3 ? "Tap 3 points on the outside edge (\(n)/3)" : (n < 6 ? "Now tap the centre of 3 bolts (\(n - 3)/3)" : "Count the bolts below"))
          .font(.headline)
        if let od = model.flangeOD {
          Text("OD " + mmText(od) + (model.flangePCD.map { " · PCD " + mmText($0) } ?? "")).font(.title3.weight(.bold).monospacedDigit())
          let m = FlangeTable.match(od: od, bolts: bolts, pcd: model.flangePCD)
          if let best = m.first {
            Text(FlangeTable.describe(best)).font(.caption.weight(.semibold))
            if m.count > 1 { Text("or " + m.dropFirst().map { "DN\($0.dn) \($0.rating)" }.joined(separator: ", ")).font(.caption2) }
          } else {
            Text("No SANS 1123 match within 8 %. Tap the rim again, just inside the edge.").font(.caption2)
          }
        }
      case .tape, .pipe:
        let done = model.lengths.reduce(0, +)
        Text(mmText(done + (model.live ?? 0))).font(.title.weight(.bold).monospacedDigit())
        Text(model.points.isEmpty ? (mode == .pipe ? "Aim at the start of the pipe, tap Start" : "Aim at the first point, tap +")
             : (model.live.map { "This length " + mmText($0) } ?? "") + (model.lengths.count > 0 ? " · \(model.lengths.count) done" : ""))
          .font(.caption)
        if mode == .pipe && model.points.count > 1 {
          Text("Bends \(model.kinds.filter { $0 == .bend }.count) · Valves \(model.kinds.filter { $0 == .valve }.count) · Tees \(model.kinds.filter { $0 == .tee }.count) · Flanges \(model.kinds.filter { $0 == .flange }.count)")
            .font(.caption2)
        }
      }
    }
    .foregroundStyle(.white)
    .padding(.horizontal, 16).padding(.vertical, 10)
    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
  }

  @ViewBuilder private var controls: some View {
    VStack(spacing: 10) {
      if mode == .flange && model.points.count >= 3 {
        Stepper("Bolts: \(bolts)", value: $bolts, in: 4...24, step: 4)
          .foregroundStyle(.white).padding(10).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
      }
      if mode == .pipe && !model.points.isEmpty {
        HStack(spacing: 8) {
          ForEach([PipePointKind.bend, .valve, .tee, .flange], id: \.self) { k in
            Button { model.add(k) } label: {
              Text("+ " + k.title).font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            }.foregroundStyle(.white)
          }
        }
      }
      HStack(spacing: 12) {
        Button { model.undo() } label: {
          Label("Undo", systemImage: "arrow.uturn.backward").font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14).padding(.vertical, 12).background(.black.opacity(0.6), in: Capsule())
        }.foregroundStyle(.white).disabled(model.points.isEmpty)
        Spacer()
        if !(mode == .pipe && !model.points.isEmpty) {
          Button { model.add() } label: {
            Image(systemName: mode == .height ? "arrow.down.to.line" : "plus").font(.title.weight(.bold))
              .frame(width: 72, height: 72).background(Color.yellow, in: Circle())
          }.foregroundStyle(.black)
          .accessibilityLabel(mode == .height ? "Measure" : (mode == .pipe ? "Start" : "Add point"))
        }
        Spacer()
        Button {
          title = ""
          naming = true
        } label: {
          Text("Save").font(.subheadline.weight(.bold)).padding(.horizontal, 18).padding(.vertical, 12)
            .background(canSave ? Fieldwork.blue : Color.gray, in: Capsule())
        }.foregroundStyle(.white).disabled(!canSave)
      }
    }
  }

  private func save() {
    store.reload()
    let id = SiteIO.newID()
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let photo = SiteIO.saveJPEG(stamp(model.snapshot(), stampText(name)), dir: "measures", id: id, siteFolder: store.folder)
    switch mode {
    case .flange:
      let od = model.flangeOD ?? 0
      let best = FlangeTable.match(od: od, bolts: bolts, pcd: model.flangePCD).first
      let auto = best.map { "Flange DN\($0.dn) \($0.rating), \(bolts) bolts" } ?? "Flange, \(bolts) bolts"
      let m = PhoneMeasure(id: id, title: name.isEmpty ? auto : name, mode: "flange",
                           lengths: [od] + (model.flangePCD.map { [$0] } ?? []), photo: photo)
      var l = store.site.phoneMeasures ?? []
      l.append(m)
      store.site.phoneMeasures = l
    case .tape, .height:
      let lengths = mode == .height ? [model.height ?? 0] : model.lengths
      let m = PhoneMeasure(id: id, title: name.isEmpty ? (mode == .height ? "Height" : "Measurement") : name,
                           mode: mode == .height ? "height" : "tape", lengths: lengths, photo: photo)
      var l = store.site.phoneMeasures ?? []
      l.append(m)
      store.site.phoneMeasures = l
    case .pipe:
      let r = PipeRun(id: id, title: name.isEmpty ? "Pipe run" : name, dn: dn.trimmingCharacters(in: .whitespaces),
                      material: material.trimmingCharacters(in: .whitespaces), kinds: model.kinds,
                      points: model.points.map { [$0.x, $0.y, $0.z] }, lengths: model.lengths, photo: photo)
      var l = store.site.pipeRuns ?? []
      l.append(r)
      store.site.pipeRuns = l
    }
    store.save()
    model.points = []
    model.kinds = []
    model.height = nil
  }

  private func stampText(_ name: String) -> String {
    switch mode {
    case .height: return (name.isEmpty ? "Height" : name) + ": " + mmText(model.height ?? 0)
    case .flange: return (name.isEmpty ? "Flange" : name) + ": OD " + mmText(model.flangeOD ?? 0) + (model.flangePCD.map { ", PCD " + mmText($0) } ?? "") + ", \(bolts) bolts"
    case .tape, .pipe:
      let parts = model.lengths.map(mmText)
      return (name.isEmpty ? mode.title : name) + ": " + mmText(model.lengths.reduce(0, +)) + (parts.count > 1 ? " (" + parts.joined(separator: " + ") + ")" : "")
    }
  }
}

/// writes the measured value along the bottom of the photo, so the picture explains itself
func stamp(_ img: UIImage, _ text: String) -> UIImage {
  let size = img.size
  guard size.width > 10, size.height > 10 else { return img }
  let r = UIGraphicsImageRenderer(size: size)
  return r.image { _ in
    img.draw(at: .zero)
    let fs = max(18, size.width / 28)
    let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: fs, weight: .bold), .foregroundColor: UIColor.white]
    let str = NSAttributedString(string: text, attributes: attrs)
    let box = str.boundingRect(with: CGSize(width: size.width - fs * 2, height: size.height / 3), options: [.usesLineFragmentOrigin], context: nil)
    let bg = CGRect(x: 0, y: size.height - box.height - fs * 1.2, width: size.width, height: box.height + fs * 1.2)
    UIColor.black.withAlphaComponent(0.6).setFill()
    UIRectFill(bg)
    str.draw(with: CGRect(x: fs, y: bg.minY + fs * 0.6, width: size.width - fs * 2, height: box.height), options: [.usesLineFragmentOrigin], context: nil)
  }
}

/// full-screen photo: pinch to zoom, share
struct PhotoViewer: View {
  let url: URL
  let title: String
  var onDone: () -> Void
  @State private var zoom: CGFloat = 1
  @State private var base: CGFloat = 1
  var body: some View {
    NavigationStack {
      Group {
        if let img = UIImage(contentsOfFile: url.path) {
          ScrollView([.horizontal, .vertical]) {
            Image(uiImage: img).resizable().scaledToFit()
              .frame(width: UIScreen.main.bounds.width * zoom)
          }
          .gesture(MagnificationGesture()
            .onChanged { zoom = min(6, max(1, base * $0)) }
            .onEnded { _ in base = zoom })
          .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2.5; base = zoom }
        } else {
          Text("The photo couldn't be opened.").foregroundStyle(.secondary)
        }
      }
      .background(Color.black)
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { onDone() } }
        ToolbarItem(placement: .primaryAction) { ShareLink(item: url) { Image(systemName: "square.and.arrow.up") } }
      }
    }
  }
}

struct PhotoRef: Identifiable {
  let url: URL
  let title: String
  var id: String { url.path }
}

/// Measure tab: the two buttons and what's been saved
struct PhoneMeasureSection: View {
  @ObservedObject var store: SiteStore
  @State private var mode: PhoneMeasureMode?
  @State private var viewing: PhotoRef?
  @State private var renaming: String?
  @State private var newName = ""

  var body: some View {
    Section {
      LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
        tile("Measure with phone", "ruler") { mode = .tape }
        tile("Height to floor", "arrow.down.to.line") { mode = .height }
        tile("Pipe run", "point.topleft.down.to.point.bottomright.curvepath") { mode = .pipe }
        tile("Flange size", "circle.circle") { mode = .flange }
      }
      .disabled(!ARWorldTrackingConfiguration.isSupported)
      .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
      ForEach((store.site.phoneMeasures ?? []).sorted { $0.date > $1.date }) { m in
        Button { open(m.photo, m.title) } label: {
          row(m.photo, m.title, measureText(m), m.date)
        }.buttonStyle(.plain)
          .swipeActions {
            Button("Delete", role: .destructive) { deleteMeasure(m) }
            Button("Rename") { newName = m.title; renaming = m.id }.tint(Fieldwork.blue)
          }
      }
      ForEach((store.site.pipeRuns ?? []).sorted { $0.date > $1.date }) { r in
        Button { open(r.photo, r.title) } label: {
          row(r.photo, r.title + (r.dn.isEmpty ? "" : " · DN\(r.dn)"),
              String(format: "%.2f m", r.totalM) + " · bends \(r.count(.bend)) · valves \(r.count(.valve)) · tees \(r.count(.tee)) · flanges \(r.count(.flange))",
              r.date)
        }.buttonStyle(.plain)
          .swipeActions {
            Button("Delete", role: .destructive) { deleteRun(r) }
            Button("Rename") { newName = r.title; renaming = r.id }.tint(Fieldwork.blue)
          }
      }
    } header: { Text("Measure with phone") } footer: {
      Text("LiDAR measuring is about ±1 cm within 2-3 m. Use it to check; the tape is the truth. Pipe runs go into the draft BoQ.")
    }
    .fullScreenCover(item: $mode) { m in
      PhoneMeasureScreen(store: store, mode: m) { mode = nil }
    }
    .fullScreenCover(item: $viewing) { v in
      PhotoViewer(url: v.url, title: v.title) { viewing = nil }
    }
    .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Name", text: $newName)
      Button("Save") { rename() }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
  }

  private func measureText(_ m: PhoneMeasure) -> String {
    switch m.mode {
    case "height": return "Height " + mmText(m.total)
    case "flange": return "OD " + mmText(m.lengths.first ?? 0) + (m.lengths.count > 1 ? " · PCD " + mmText(m.lengths[1]) : "")
    default: return mmText(m.total) + (m.lengths.count > 1 ? " (" + m.lengths.map(mmText).joined(separator: " + ") + ")" : "")
    }
  }

  private func open(_ photo: String?, _ title: String) {
    guard let p = photo, SiteIO.isSafeExtra(p) else { return }
    viewing = PhotoRef(url: store.folder.appendingPathComponent(p), title: title)
  }

  private func rename() {
    let t = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let id = renaming, !t.isEmpty else { renaming = nil; return }
    store.reload()
    if var l = store.site.phoneMeasures, let i = l.firstIndex(where: { $0.id == id }) { l[i].title = t; store.site.phoneMeasures = l }
    if var l = store.site.pipeRuns, let i = l.firstIndex(where: { $0.id == id }) { l[i].title = t; store.site.pipeRuns = l }
    store.save()
    renaming = nil
  }

  private func tile(_ t: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(spacing: 6) {
        Image(systemName: icon).font(.title3).foregroundStyle(Fieldwork.blue)
        Text(t).font(.caption.weight(.semibold)).foregroundStyle(Fieldwork.ink).multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity, minHeight: 64)
      .padding(.vertical, 6)
      .background(Fieldwork.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }.buttonStyle(.plain)
  }

  private func row(_ photo: String?, _ title: String, _ detail: String, _ date: Date) -> some View {
    HStack(spacing: 12) {
      if let p = photo, SiteIO.isSafeExtra(p), let img = UIImage(contentsOfFile: store.folder.appendingPathComponent(p).path) {
        Image(uiImage: img).resizable().scaledToFill().frame(width: 52, height: 52)
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      } else {
        RoundedRectangle(cornerRadius: 8).fill(Fieldwork.paper).frame(width: 52, height: 52)
          .overlay(Image(systemName: "ruler").foregroundStyle(Fieldwork.secondary))
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
        Text(detail).font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(2)
        Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(Fieldwork.secondary)
      }
    }
  }

  private func deleteMeasure(_ m: PhoneMeasure) {
    store.reload()
    if let p = m.photo, SiteIO.isSafeExtra(p) { try? FileManager.default.removeItem(at: store.folder.appendingPathComponent(p)) }
    store.site.phoneMeasures = (store.site.phoneMeasures ?? []).filter { $0.id != m.id }
    store.save()
  }

  private func deleteRun(_ r: PipeRun) {
    store.reload()
    if let p = r.photo, SiteIO.isSafeExtra(p) { try? FileManager.default.removeItem(at: store.folder.appendingPathComponent(p)) }
    store.site.pipeRuns = (store.site.pipeRuns ?? []).filter { $0.id != r.id }
    store.save()
  }
}


// MARK: - Pump health: vibration with the phone's motion sensor

/// Measures vibration velocity (mm/s RMS) with the phone lying flat on a bearing housing.
/// The phone samples at about 100 Hz, so it sees roughly 10-50 Hz: running speed on 4- and 6-pole
/// pumps (1480 / 980 rpm) and looseness / imbalance, not bearing tones. A trend tool, not a vibration analyser.
@MainActor
final class VibrationMeter: ObservableObject {
  struct Result { var rms: Double; var peakHz: Double; var rate: Double }
  private let motion = CMMotionManager()
  private var samples: [SIMD3<Double>] = []
  private var t0 = Date()
  private var length = 20.0
  @Published var running = false
  @Published var progress = 0.0
  @Published var result: Result?
  @Published var error: String?

  func start(seconds: Double = 20) {
    guard motion.isAccelerometerAvailable else { error = "This phone's motion sensor isn't available."; return }
    samples = []
    result = nil
    error = nil
    length = seconds
    running = true
    progress = 0
    t0 = Date()
    motion.accelerometerUpdateInterval = 1.0 / 100
    motion.startAccelerometerUpdates(to: .main) { [weak self] d, _ in
      guard let self, let d else { return }
      let a = SIMD3(d.acceleration.x, d.acceleration.y, d.acceleration.z)
      Task { @MainActor in
        guard self.running else { return }
        self.samples.append(a)
        let el = Date().timeIntervalSince(self.t0)
        self.progress = min(1, el / self.length)
        if el >= self.length { self.finish(el) }
      }
    }
  }

  func cancel() {
    motion.stopAccelerometerUpdates()
    running = false
  }

  private func finish(_ seconds: Double) {
    motion.stopAccelerometerUpdates()
    running = false
    let n = samples.count
    guard n > 200 else { error = "Too few readings. Try again."; return }
    let rate = Double(n) / seconds
    let dt = 1 / rate
    let fc = 10.0
    let alpha = 1 / (1 + 2 * Double.pi * fc * dt) // first-order high-pass
    var axisRMS = [Double](repeating: 0, count: 3)
    var velocities = [[Double]](repeating: [], count: 3)
    for k in 0..<3 {
      let a = samples.map { $0[k] * 9.80665 }
      let mean = a.reduce(0, +) / Double(n)
      var hpA = 0.0, prevA = a[0] - mean, v = 0.0, hpV = 0.0, prevV = 0.0
      var vel: [Double] = []
      vel.reserveCapacity(n)
      for i in 0..<n {
        let x = a[i] - mean
        hpA = alpha * (hpA + x - prevA); prevA = x
        v += hpA * dt
        hpV = alpha * (hpV + v - prevV); prevV = v
        vel.append(hpV * 1000) // mm/s
      }
      let skip = min(n / 4, Int(rate)) // let the filters settle
      let part = vel[skip...]
      axisRMS[k] = (part.reduce(0) { $0 + $1 * $1 } / Double(part.count)).squareRoot()
      velocities[k] = Array(part)
    }
    let rms = (axisRMS.reduce(0) { $0 + $1 * $1 }).squareRoot()
    // strongest frequency on the axis that moves most (plain DFT, 0.5 Hz steps)
    let k = axisRMS.firstIndex(of: axisRMS.max() ?? 0) ?? 0
    let v = velocities[k]
    var best = 0.0, bestHz = 0.0
    var f = 5.0
    while f <= min(rate / 2 - 1, 60) {
      var re = 0.0, im = 0.0
      let w = 2 * Double.pi * f * dt
      for (i, x) in v.enumerated() { re += x * cos(w * Double(i)); im += x * sin(w * Double(i)) }
      let m = re * re + im * im
      if m > best { best = m; bestHz = f }
      f += 0.5
    }
    result = Result(rms: rms, peakHz: bestHz, rate: rate)
  }

  /// ISO 10816-3, group 2 machines (15-300 kW): zone limits in mm/s RMS
  static func zone(_ rms: Double, rigid: Bool) -> (String, String, Color) {
    let l = rigid ? (1.4, 2.8, 4.5) : (2.3, 4.5, 7.1)
    if rms <= l.0 { return ("A", "Good (new machine)", .green) }
    if rms <= l.1 { return ("B", "OK for long-term running", .green) }
    if rms <= l.2 { return ("C", "Not OK long-term: plan a repair", .orange) }
    return ("D", "Damage likely: act now", .red)
  }
}

struct VibrationSheet: View {
  var onUse: (Double, String) -> Void
  var onCancel: () -> Void
  @StateObject private var meter = VibrationMeter()
  @State private var rigid = true
  @State private var countdown: Int?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Label("Lay the phone flat on the bearing housing (motor or pump end), screen up, case off if it's thick.", systemImage: "iphone.gen3")
          Label("Hold it down lightly with one finger, or let it rest on its own. Don't move it.", systemImage: "hand.point.down")
          Picker("Foundation", selection: $rigid) {
            Text("Rigid (concrete plinth)").tag(true)
            Text("Flexible (steel frame)").tag(false)
          }
        }
        Section {
          if let c = countdown {
            Text("Starting in \(c)…").font(.title2.weight(.bold))
          } else if meter.running {
            ProgressView(value: meter.progress) { Text("Measuring… keep still") }
          } else if let r = meter.result {
            let z = VibrationMeter.zone(r.rms, rigid: rigid)
            VStack(alignment: .leading, spacing: 6) {
              Text(String(format: "%.1f mm/s", r.rms)).font(.largeTitle.weight(.bold).monospacedDigit())
              Text("Zone \(z.0): \(z.1)").font(.headline).foregroundStyle(z.2)
              Text(String(format: "Strongest at %.1f Hz (%.0f rpm) · %.0f readings a second", r.peakHz, r.peakHz * 60, r.rate))
                .font(.caption).foregroundStyle(.secondary)
            }
            Button("Use this reading") {
              onUse(r.rms, String(format: "vibration %.1f mm/s zone %@ (%@), peak %.1f Hz", r.rms, z.0, rigid ? "rigid" : "flexible", r.peakHz))
            }.buttonStyle(.borderedProminent)
          }
          if !meter.running && countdown == nil {
            Button(meter.result == nil ? "Start (20 s)" : "Measure again") { begin() }
          }
          if let e = meter.error { Text(e).foregroundStyle(.red) }
        } footer: {
          Text("ISO 10816-3 zones for 15-300 kW machines. The phone sees about 10-50 Hz, so it catches running speed, imbalance and looseness but not bearing tones. Use it to compare visits, not as a full vibration survey.")
        }
      }
      .navigationTitle("Pump health")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { meter.cancel(); onCancel() } } }
    }
  }

  private func begin() {
    countdown = 3
    Task { @MainActor in
      for c in [2, 1] {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        countdown = c
      }
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      countdown = nil
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      try? await Task.sleep(nanoseconds: 300_000_000)
      meter.start()
    }
  }
}

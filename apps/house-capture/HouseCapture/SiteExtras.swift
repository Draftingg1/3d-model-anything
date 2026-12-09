import ARKit
import CoreLocation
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
    case .pump: return ["Suction (bar)", "Delivery (bar)", "Hours (h)", "Running? (yes/no)"]
    case .motor: return ["Current L1 (A)", "Current L2 (A)", "Current L3 (A)", "Voltage (V)", "Hours (h)"]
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
              VStack(alignment: .leading, spacing: 2) {
                Text(r.date.formatted(date: .abbreviated, time: .shortened)).font(.caption.weight(.semibold))
                Text(Readings.summary(r, item.kind)).font(.caption).foregroundStyle(Fieldwork.secondary)
              }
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
        CameraPicker { img in
          camera = false
          if let img { photo = img }
        }.ignoresSafeArea()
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
  case tape, height, pipe
  var id: String { rawValue }
  var title: String {
    switch self {
    case .tape: return "Measure with phone"
    case .height: return "Height to floor"
    case .pipe: return "Pipe run"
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
    if let last = points.last, let a = aim {
      live = Double(simd_distance(last, snapped(a, from: last))) * 1000
    } else { live = nil }
    redraw()
  }

  func add(_ kind: PipePointKind = .start) {
    guard var p = aim else { status = "Aim the crosshair at a surface first"; return }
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

  var lengths: [Double] {
    guard points.count > 1 else { return [] }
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
      s.geometry?.firstMaterial?.diffuse.contents = mode == .pipe ? color(kinds[i]) : UIColor.systemYellow
      s.geometry?.firstMaterial?.lightingModel = .constant
      s.simdPosition = p
      root.addChildNode(s)
      if i > 0 { root.addChildNode(line(points[i - 1], p, .systemYellow)) }
    }
    if mode != .height, let last = points.last, let a = aim {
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

  init(store: SiteStore, mode: PhoneMeasureMode, onClose: @escaping () -> Void) {
    self.store = store
    self.mode = mode
    self.onClose = onClose
    _model = StateObject(wrappedValue: PhoneMeasureModel(mode: mode))
  }

  private var canSave: Bool {
    switch mode {
    case .height: return model.height != nil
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
          if mode != .height {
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
    let photo = SiteIO.saveJPEG(model.snapshot(), dir: "measures", id: id, siteFolder: store.folder)
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    switch mode {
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
}

/// Measure tab: the two buttons and what's been saved
struct PhoneMeasureSection: View {
  @ObservedObject var store: SiteStore
  @State private var mode: PhoneMeasureMode?

  var body: some View {
    Section {
      HStack(spacing: 10) {
        tile("Measure with phone", "ruler") { mode = .tape }
        tile("Height to floor", "arrow.down.to.line") { mode = .height }
        tile("Pipe run", "point.topleft.down.to.point.bottomright.curvepath") { mode = .pipe }
      }
      .disabled(!ARWorldTrackingConfiguration.isSupported)
      .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
      ForEach((store.site.phoneMeasures ?? []).sorted { $0.date > $1.date }) { m in
        row(m.photo, m.title,
            (m.mode == "height" ? "Height " : "") + mmText(m.total) + (m.lengths.count > 1 ? " (" + m.lengths.map(mmText).joined(separator: " + ") + ")" : ""),
            m.date)
          .swipeActions { Button("Delete", role: .destructive) { deleteMeasure(m) } }
      }
      ForEach((store.site.pipeRuns ?? []).sorted { $0.date > $1.date }) { r in
        row(r.photo, r.title + (r.dn.isEmpty ? "" : " · DN\(r.dn)"),
            String(format: "%.2f m", r.totalM) + " · bends \(r.count(.bend)) · valves \(r.count(.valve)) · tees \(r.count(.tee)) · flanges \(r.count(.flange))",
            r.date)
          .swipeActions { Button("Delete", role: .destructive) { deleteRun(r) } }
      }
    } header: { Text("Measure with phone") } footer: {
      Text("LiDAR measuring is about ±1 cm within 2-3 m. Use it to check; the tape is the truth. Pipe runs go into the draft BoQ.")
    }
    .fullScreenCover(item: $mode) { m in
      PhoneMeasureScreen(store: store, mode: m) { mode = nil }
    }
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

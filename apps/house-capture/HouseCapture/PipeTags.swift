import SwiftUI
import UIKit
import simd

// Clarity Site: pipe tags (L1, L2… coloured by DN in the 3D viewer and listed in the register) and the
// tape vs scan check (type or photograph the tape reading, the app compares it with the scan).

// MARK: - Pipe list

struct SitePipe: Identifiable {
  var id: String
  /// "L1"
  var tag: String
  var text: String
  var od: Float
  var dn: Int?
  var room: String
  /// house frame (for the viewer)
  var position: SIMD3<Float>?
  var axis: SIMD3<Float>?

  var label: String { tag + (dn.map { " DN\($0)" } ?? "") + String(format: " · %.0f", od) }
}

enum SitePipes {
  /// every Pipe note in the given sessions, numbered L1, L2… in the order they were taken
  static func list(_ sessions: [(folder: URL, toHouse: simd_float4x4, id: String)]) -> [SitePipe] {
    var all: [(FieldNote, simd_float4x4, String)] = []
    for s in sessions {
      for n in FieldNotesFile.load(ScanBundle(url: s.folder)) where n.kind == .pipe && n.pipeOD != nil {
        all.append((n, s.toHouse, s.id))
      }
    }
    all.sort { $0.0.createdAt < $1.0.createdAt }
    return all.enumerated().map { i, e in
      let (n, m, sid) = e
      var p: SIMD3<Float>?
      if let q = n.position, q.count == 3 { p = simd_make_float3(m * SIMD4(q[0], q[1], q[2], 1)) }
      var a: SIMD3<Float>?
      if let q = n.pipeAxis, q.count == 3 { a = simd_normalize(simd_make_float3(m * SIMD4(q[0], q[1], q[2], 0))) }
      return SitePipe(id: sid + n.id, tag: "L\(i + 1)", text: n.text, od: n.pipeOD ?? 0, dn: n.pipeDN, room: n.roomName, position: p, axis: a)
    }
  }

  static func list(house: HouseProject) -> [SitePipe] {
    list(house.sessions.map { (folder: house.bundle(for: $0).url, toHouse: house.toHouse($0), id: $0.id) })
  }

  static func color(_ dn: Int?) -> UIColor {
    switch dn ?? 0 {
    case 1..<65: return UIColor(red: 0.30, green: 0.62, blue: 1.00, alpha: 1)
    case 65..<100: return UIColor(red: 0.10, green: 0.75, blue: 0.75, alpha: 1)
    case 100..<150: return UIColor(red: 0.20, green: 0.80, blue: 0.40, alpha: 1)
    case 150..<200: return UIColor(red: 1.00, green: 0.60, blue: 0.15, alpha: 1)
    case 200..<250: return UIColor(red: 0.95, green: 0.25, blue: 0.25, alpha: 1)
    case 250..<300: return UIColor(red: 0.65, green: 0.35, blue: 0.95, alpha: 1)
    case 300...: return UIColor(red: 1.00, green: 0.40, blue: 0.70, alpha: 1)
    default: return UIColor(white: 0.6, alpha: 1)
    }
  }
}

struct PipeListScreen: View {
  let house: HouseProject
  @State private var pipes: [SitePipe] = []

  var body: some View {
    List {
      if pipes.isEmpty {
        Text("No pipe readings yet. In a scan, open the tools, tap Pipe and press the camera button 3 times on the pipe.").font(.footnote).foregroundStyle(.secondary)
      }
      ForEach(pipes) { p in
        HStack(spacing: 12) {
          Text(p.tag).font(.headline.monospaced()).foregroundStyle(.white).frame(width: 46, height: 30)
            .background(Color(SitePipes.color(p.dn)), in: RoundedRectangle(cornerRadius: 7))
          VStack(alignment: .leading, spacing: 2) {
            Text(p.text).font(.subheadline).lineLimit(2)
            Text(p.room).font(.caption2).foregroundStyle(.secondary)
          }
          Spacer()
          VStack(alignment: .trailing, spacing: 2) {
            Text(p.dn.map { "DN\($0)" } ?? "–").font(.subheadline.weight(.bold))
            Text(String(format: "OD %.0f", p.od)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }
        }
      }
    }
    .clarityScreen()
    .navigationTitle("Pipe list")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { pipes = SitePipes.list(house: house) }
  }
}

// MARK: - Tape vs scan

struct TapeCheckScreen: View {
  let house: HouseProject
  @ObservedObject var store: SiteStore
  @State private var rows: [SiteLevel] = []
  @State private var reading: SiteLevel?
  @State private var picks: [String] = []
  @State private var pickFor: SiteLevel?
  @State private var busy = false

  private var checkable: [SiteLevel] { rows.filter { !$0.scan.isEmpty } }

  var body: some View {
    List {
      Section {
        let flagged = checkable.filter { diff($0).map { $0 > 20 } ?? false }.count
        let typed = checkable.filter { !(store.site.tapeReadings?[$0.id] ?? "").isEmpty }.count
        Text("\(typed) of \(checkable.count) checked · \(flagged) more than 20 mm off").font(.subheadline.weight(.semibold))
          .foregroundStyle(flagged > 0 ? Color.red : Color.primary)
      } footer: { Text("Type what the tape says, or photograph the tape at the reading and pick the number. The tape is the truth: anything more than 20 mm off the scan is flagged.") }
      ForEach(checkable) { l in
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(l.text).font(.subheadline).lineLimit(2)
            Spacer()
            Text("Scan " + l.scan.map { String(format: "%.0f", $0) }.joined(separator: " × ")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }
          HStack {
            TextField(l.scan.count == 2 ? "Tape, e.g. 420 x 420" : "Tape (mm)", text: Binding(
              get: { store.site.tapeReadings?[l.id] ?? "" },
              set: { v in var d = store.site.tapeReadings ?? [:]; d[l.id] = v; store.site.tapeReadings = d; store.save() }))
              .keyboardType(.numbersAndPunctuation).textFieldStyle(.roundedBorder).font(.subheadline.monospacedDigit())
            Button { reading = l } label: { Image(systemName: "camera.viewfinder") }.buttonStyle(.bordered).accessibilityLabel("Read the tape from a photo")
            if let d = diff(l) {
              Text(String(format: "%@%.0f", d > 20 ? "⚠︎ " : "✓ ", d)).font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(d > 20 ? Color.red : Color.green).frame(width: 64, alignment: .trailing)
            }
          }
          Text("\(l.room) · \(l.session)").font(.caption2).foregroundStyle(.secondary)
        }
      }
    }
    .clarityScreen()
    .navigationTitle("Tape vs scan")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { rows = SiteLevels.all(house) }
    .overlay { if busy { ProgressView("Reading the tape…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
    .fullScreenCover(item: $reading) { l in
      CameraPicker(mode: .photo, onPhoto: { img in read(img, for: l) }, onVideo: { _ in }, onDone: { reading = nil }).ignoresSafeArea()
    }
    .confirmationDialog("Which number is the tape reading?", isPresented: Binding(get: { pickFor != nil }, set: { if !$0 { pickFor = nil } }), titleVisibility: .visible) {
      ForEach(picks, id: \.self) { p in
        Button(p + " mm") {
          if let l = pickFor { var d = store.site.tapeReadings ?? [:]; d[l.id] = p; store.site.tapeReadings = d; store.save() }
          pickFor = nil
        }
      }
      Button("Cancel", role: .cancel) { pickFor = nil }
    }
  }

  /// largest difference between tape and scan, mm
  private func diff(_ l: SiteLevel) -> Float? {
    let typed = (store.site.tapeReadings?[l.id] ?? "").replacingOccurrences(of: ",", with: ".")
    let nums = typed.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Float($0) }
    guard nums.count >= min(l.scan.count, 2), !nums.isEmpty else { return nil }
    return zip(nums, l.scan).map { abs($0 - $1) }.max()
  }

  private func read(_ image: UIImage, for l: SiteLevel) {
    busy = true
    Task {
      let lines = await Nameplate.read(image)
      busy = false
      var seen = Set<String>()
      let nums = lines.joined(separator: " ").split(whereSeparator: { !$0.isNumber }).map(String.init)
        .filter { $0.count >= 2 && $0.count <= 5 && seen.insert($0).inserted }
      // nearest to the scan value first: the tape reading should be close to it
      let target = l.scan.first ?? 0
      picks = Array(nums.sorted { abs((Float($0) ?? 0) - target) < abs((Float($1) ?? 0) - target) }.prefix(6))
      if picks.isEmpty { store.error = "No numbers found in the photo. Get closer to the tape blade, in good light." } else { pickFor = l }
    }
  }
}

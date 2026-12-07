import SwiftUI

// Clarity Site: before-you-leave checklist and the flange size tool.

// MARK: - Flange sizes (SANS 1123 1000/3 and 1600/3, mm) – Macsteel Pipes & Fittings catalogue p33–34

enum FlangeTable {
  struct Row { var dn: Int; var rating: String; var od: Double; var thick: Double; var pcd: Double; var bolts: Int; var bolt: String }

  static let rows: [Row] = {
    // dn, 1000/3 (od, thickness, pcd, holes, bolt), 1600/3 (od, thickness, pcd, holes, bolt)
    // hole 18 = M16, 22 = M20, 26 = M24. Only DN50–300 are in the table we hold; bigger sizes: look them up, don't guess.
    let t: [(Int, (Double, Double, Double, Int, String), (Double, Double, Double, Int, String))] = [
      (50, (165, 10, 125, 4, "M16"), (165, 12, 125, 4, "M16")),
      (65, (185, 12, 145, 4, "M16"), (185, 12, 145, 8, "M16")),
      (80, (200, 12, 160, 4, "M16"), (200, 14, 160, 8, "M16")),
      (100, (220, 12, 180, 8, "M16"), (220, 14, 180, 8, "M16")),
      (125, (250, 14, 210, 8, "M16"), (250, 16, 210, 8, "M16")),
      (150, (285, 16, 240, 8, "M20"), (285, 18, 240, 8, "M20")),
      (200, (340, 18, 295, 8, "M20"), (340, 22, 295, 12, "M20")),
      (250, (395, 20, 350, 12, "M20"), (405, 25, 355, 12, "M24")),
      (300, (445, 22, 400, 12, "M20"), (460, 28, 410, 12, "M24")),
    ]
    return t.flatMap { r in [Row(dn: r.0, rating: "1000/3", od: r.1.0, thick: r.1.1, pcd: r.1.2, bolts: r.1.3, bolt: r.1.4),
                             Row(dn: r.0, rating: "1600/3", od: r.2.0, thick: r.2.1, pcd: r.2.2, bolts: r.2.3, bolt: r.2.4)] }
  }()

  /// best matches for a measured flange: outside diameter, bolt count and (optional) bolt circle
  static func match(od: Double, bolts: Int?, pcd: Double?) -> [Row] {
    func score(_ r: Row) -> Double {
      var s = abs(r.od - od) / r.od
      if let bolts { s += r.bolts == bolts ? 0 : 0.2 }
      if let pcd { s += abs(r.pcd - pcd) / r.pcd }
      return s
    }
    return Array(rows.sorted { score($0) < score($1) }.prefix(3).filter { abs($0.od - od) / $0.od < 0.08 })
  }

  static func describe(_ r: Row) -> String {
    String(format: "DN%d %@ · OD %.0f, PCD %.0f, %d × %@, %.0f thick", r.dn, r.rating, r.od, r.pcd, r.bolts, r.bolt, r.thick)
  }
}

/// in the item editor: measure the flange (tape or the scan's Tape tool), count the bolts → DN and PN
struct FlangeSection: View {
  @Binding var item: EquipmentItem
  @State private var od = ""
  @State private var bolts = ""
  @State private var pcd = ""

  private var matches: [FlangeTable.Row] {
    guard let o = Double(od.replacingOccurrences(of: ",", with: ".")), o > 100 else { return [] }
    return FlangeTable.match(od: o, bolts: Int(bolts), pcd: Double(pcd.replacingOccurrences(of: ",", with: ".")))
  }

  var body: some View {
    Section {
      HStack { Text("Flange outside Ø").foregroundStyle(.secondary); Spacer(); TextField("mm", text: $od).keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 90) }
      HStack { Text("Number of bolts").foregroundStyle(.secondary); Spacer(); TextField("e.g. 8", text: $bolts).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 90) }
      HStack { Text("Bolt circle (optional)").foregroundStyle(.secondary); Spacer(); TextField("mm", text: $pcd).keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 90) }
      if !od.isEmpty && matches.isEmpty {
        Text("No SANS 1123 flange (DN50–300) within 8 % of that size. Check the measurement (outside edge to outside edge).").font(.footnote).foregroundStyle(.orange)
      }
      ForEach(Array(matches.enumerated()), id: \.offset) { i, r in
        Button {
          item.values["DN"] = String(r.dn)
          if item.kind != .pipe { item.values["PN"] = r.rating }
          var note = item.values["Ends"] ?? ""
          if item.kind == .valve && note.isEmpty { note = "Flanged \(r.rating)"; item.values["Ends"] = note }
        } label: {
          Label(FlangeTable.describe(r), systemImage: i == 0 ? "checkmark.seal" : "circle.dashed")
            .font(i == 0 ? .subheadline.weight(.semibold) : .footnote)
        }
      }
    } header: { Text("Flange size") } footer: {
      Text("Measure across the flange (tape, or Tape in the scan from edge to edge) and count the bolts. Tap a match to fill the size and flange table. Table: SANS 1123 1000/3 and 1600/3 (Macsteel catalogue) – the bolt count tells them apart on DN65 and DN80. Check the drilling before ordering.")
    }
  }
}

// MARK: - Before you leave

struct ChecklistItem: Identifiable {
  var id: String
  var title: String
  var detail: String
  var done: Bool
  /// can be marked "not on this site"
  var optional = false
}

enum SiteChecklist {
  static func make(house: HouseProject, site: SiteFile) -> [ChecklistItem] {
    let skip = Set(site.checklistSkip ?? [])
    var out: [ChecklistItem] = []
    func add(_ id: String, _ title: String, _ detail: String, _ done: Bool, optional: Bool = false) {
      out.append(ChecklistItem(id: id, title: title, detail: detail, done: done || skip.contains(id), optional: optional))
    }
    let items = site.items
    func of(_ k: EquipmentKind) -> [EquipmentItem] { items.filter { $0.kind == k } }
    let levels = SiteLevels.all(house)
    let notesText = levels.map { $0.text.lowercased() }
    func said(_ words: [String]) -> Bool { notesText.contains { t in words.contains { t.contains($0) } } }

    add("job", "Job number and site name", site.jobNumber.isEmpty || site.siteName.isEmpty ? "Fill them in at the top of the site register" : "\(site.jobNumber) \(site.siteName)",
        !site.jobNumber.isEmpty && !site.siteName.isEmpty)
    let tracked = site.videos.contains { $0.track != nil }
    add("video", "Walk-around video", site.videos.isEmpty ? "Record one with tracking: it gives the site plan" : (tracked ? "Tracked video recorded" : "Recorded, but without tracking (no site plan)"),
        !site.videos.isEmpty)
    add("scan", "Every area scanned", house.rooms.isEmpty ? "No areas scanned yet" : house.rooms.map(\.name).joined(separator: ", "), !house.rooms.isEmpty)
    add("datum", "Site datum set", (site.datumName ?? "").isEmpty ? "In a scan: Level on the floor sets the site datum" : site.datumName!, !(site.datumName ?? "").isEmpty)

    let pumps = of(.pump)
    let pumpsMissing = pumps.filter { $0.value("Make").isEmpty || $0.value("Model").isEmpty || $0.photos.isEmpty }.map(\.tag)
    add("pumpPlates", "Pump nameplates", pumps.isEmpty ? "No pumps in the register" : (pumpsMissing.isEmpty ? "\(pumps.count) pumps with make, model and photo" : "Missing on " + pumpsMissing.joined(separator: ", ")),
        !pumps.isEmpty && pumpsMissing.isEmpty, optional: true)
    let sizesMissing = pumps.filter { $0.value("Suction DN").isEmpty || $0.value("Delivery DN").isEmpty }.map(\.tag)
    add("pumpSizes", "Pump suction and delivery sizes", pumps.isEmpty ? "No pumps in the register" : (sizesMissing.isEmpty ? "All pumps have suction and delivery DN" : "Missing on " + sizesMissing.joined(separator: ", ")),
        !pumps.isEmpty && sizesMissing.isEmpty, optional: true)
    let plinthMissing = pumps.filter { $0.value("Plinth (mm)").isEmpty }.map(\.tag)
    add("plinths", "Plinth sizes", pumps.isEmpty ? "No pumps in the register" : (plinthMissing.isEmpty ? "All pump plinths measured" : "Missing on " + plinthMissing.joined(separator: ", ")),
        !pumps.isEmpty && plinthMissing.isEmpty, optional: true)
    let motorsMissing = of(.motor).filter { $0.value("Power (kW)").isEmpty }.map(\.tag)
    add("motors", "Motor kW", of(.motor).isEmpty ? "No motors in the register" : (motorsMissing.isEmpty ? "All motors have kW" : "Missing on " + motorsMissing.joined(separator: ", ")),
        !of(.motor).isEmpty && motorsMissing.isEmpty, optional: true)
    let valvesMissing = of(.valve).filter { $0.value("DN").isEmpty || $0.value("PN").isEmpty }.map(\.tag)
    add("valves", "Valve sizes (DN and PN)", of(.valve).isEmpty ? "No valves in the register" : (valvesMissing.isEmpty ? "\(of(.valve).count) valves sized" : "Missing on " + valvesMissing.joined(separator: ", ")),
        !of(.valve).isEmpty && valvesMissing.isEmpty, optional: true)
    add("mcc", "MCC / panel", of(.panel).isEmpty && of(.kiosk).isEmpty ? "No panel or kiosk recorded" : "Recorded", !of(.panel).isEmpty || !of(.kiosk).isEmpty, optional: true)
    let pipeNotes = levels.filter { $0.display.hasPrefix("OD") }.count
    add("pipes", "Pipe sizes", pipeNotes == 0 && of(.pipe).isEmpty ? "Use Pipe in the scan, or add pipe runs" : "\(pipeNotes) pipe readings, \(of(.pipe).count) pipe runs", pipeNotes > 0 || !of(.pipe).isEmpty)
    let mentions = OpeningChecklist.mentions(house.url)
    let measured = OpeningChecklist.measured(house: house, current: nil)
    let open = mentions.filter { m in !measured.contains { $0.tag?.lowercased() == m.label.lowercased() } && (site.openingSizes?[m.label] ?? "").isEmpty }
    add("openings", "Doors, windows and openings", mentions.isEmpty ? (measured.isEmpty ? "None measured yet: use Opening in the scan" : "\(measured.count) measured") : (open.isEmpty ? "All \(mentions.count) from the video measured" : "Still to measure: " + open.map(\.label).joined(separator: ", ")),
        mentions.isEmpty ? !measured.isEmpty : open.isEmpty)
    let hoists = of(.hoist)
    add("hoist", "Crane / hoist beam height", hoists.isEmpty ? "No hoist recorded (mark not on this site if there is none)" : (hoists.allSatisfy { !$0.value("Beam height (mm)").isEmpty } ? "Measured" : "Beam height missing"),
        !hoists.isEmpty && hoists.allSatisfy { !$0.value("Beam height (mm)").isEmpty }, optional: true)
    add("wetwell", "Wet well depth", said(["wet well", "sump"]) ? "Level taken" : "Level the wet well floor (say \u{201C}wet well floor\u{201D} in the level note)", said(["wet well", "sump"]), optional: true)
    add("inout", "Inlet and outlet levels", said(["inlet"]) && said(["outlet", "delivery", "rising main"]) ? "Both taken" : "Level the inlet and the outlet / delivery pipe inverts",
        said(["inlet"]) && said(["outlet", "delivery", "rising main"]), optional: true)
    let unrated = items.filter { $0.condition == .none }.map(\.tag)
    add("condition", "Condition rated", items.isEmpty ? "No equipment yet" : (unrated.isEmpty ? "All items rated" : "Not rated: " + unrated.prefix(6).joined(separator: ", ") + (unrated.count > 6 ? "…" : "")),
        !items.isEmpty && unrated.isEmpty)
    let backup = SiteBackup.status(house)
    add("backup", "Site backed up", backup.text, backup.ok && site.lastBackup != nil)
    return out
  }
}

struct SiteChecklistScreen: View {
  let house: HouseProject
  @ObservedObject var store: SiteStore
  @State private var items: [ChecklistItem] = []

  var body: some View {
    List {
      Section {
        let done = items.filter(\.done).count
        VStack(alignment: .leading, spacing: 8) {
          HStack(alignment: .firstTextBaseline) {
            Text("\(done) of \(items.count) done").font(.title3.weight(.bold)).foregroundStyle(Fieldwork.ink)
            Spacer()
            if !items.isEmpty && done == items.count { ClarityTag(text: "Ready to leave", color: Fieldwork.green) }
          }
          ClarityProgressBar(fraction: Double(done) / Double(max(items.count, 1)), tint: done == items.count ? Fieldwork.green : Fieldwork.amber)
        }.padding(.vertical, 4)
      } footer: { Text("Ticks itself from the register, the scans and the notes. Mark items that don't apply as not on this site.") }
      Section {
        ForEach(items) { c in
          HStack(alignment: .top, spacing: 12) {
            Image(systemName: c.done ? "checkmark.circle.fill" : "circle").foregroundStyle(c.done ? Fieldwork.green : Fieldwork.amber).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
              Text(c.title).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
              Text(skipped(c) ? "Not on this site" : c.detail).font(.caption).foregroundStyle(Fieldwork.secondary)
            }
          }
          .swipeActions {
            if c.optional {
              Button(skipped(c) ? "Undo" : "Not on site") { toggleSkip(c) }.tint(skipped(c) ? .blue : .gray)
            }
          }
        }
      }
    }
    .clarityScreen()
    .navigationTitle("Before you leave")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { items = SiteChecklist.make(house: house, site: store.site) }
  }

  private func skipped(_ c: ChecklistItem) -> Bool { store.site.checklistSkip?.contains(c.id) ?? false }

  private func toggleSkip(_ c: ChecklistItem) {
    var s = store.site.checklistSkip ?? []
    if let i = s.firstIndex(of: c.id) { s.remove(at: i) } else { s.append(c.id) }
    store.site.checklistSkip = s
    store.save()
    items = SiteChecklist.make(house: house, site: store.site)
  }
}

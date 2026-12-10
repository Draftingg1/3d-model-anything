import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

@main
struct HouseCaptureApp: App {
  var body: some Scene {
    WindowGroup {
      #if DEBUG
      let args = ProcessInfo.processInfo.arguments
      if let preview = PreviewDebug.launchView() {
        preview // -preview-house <folder> (see PreviewDebug.swift)
      } else if args.contains("-diag") {
        DiagnosticsView()
      } else if args.contains("-selftest") {
        SelfTestView()
      } else if args.contains("-autotest") || args.contains("-autotest-continue") {
        AutoTestView(continueLatest: args.contains("-autotest-continue"))
      } else {
        RootTabs()
      }
      #else
      RootTabs()
      #endif
    }
  }
}

/// Houses scanned over several sessions
struct HomeView: View {
  @State private var houses: [HouseProject] = []
  @State private var path: [String] = [] // house ids
  @State private var capture: CaptureController?
  @State private var error: String?
  @State private var naming = false
  @State private var importing = false
  @State private var working = false
  @State private var newName = ""
  @State private var deleting: HouseProject?
  /// bumped when a capture closes so the house screen reloads
  @State private var generation = 0
  @State private var openedFromArgs = false
  @State private var query = ""
  /// house id → job number, item count and backup status for the site cards
  @State private var siteInfo: [String: SiteCardInfo] = [:]

  private var shownHouses: [HouseProject] {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !q.isEmpty else { return houses }
    return houses.filter { h in
      h.name.lowercased().contains(q) || (siteInfo[h.id]?.job.lowercased().contains(q) ?? false)
    }
  }

  @AppStorage(ClarityTheme.key) private var sunMode = false

  private var homeHeader: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("CLARITY INSTALLATIONS").font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(Fieldwork.headerText)
      Text("Sites").font(.largeTitle.weight(.bold)).foregroundStyle(sunMode ? Color.white : Fieldwork.ink)
      if !houses.isEmpty {
        HStack(spacing: 8) {
          Image(systemName: "magnifyingglass").foregroundStyle(Fieldwork.secondary)
          TextField("Search job number or site", text: $query)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .foregroundStyle(Fieldwork.ink)
          if !query.isEmpty {
            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Fieldwork.secondary) }
              .accessibilityLabel("Clear search")
          }
        }
        .padding(.horizontal, 12).frame(minHeight: 48)
        .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.top, 4)
      }
    }
    .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Fieldwork.header)
  }

  /// the site you worked on last: open it or start scanning in one tap
  private func carryOn(_ h: HouseProject) -> some View {
    let info = siteInfo[h.id]
    return VStack(alignment: .leading, spacing: 12) {
      Text("CARRY ON").font(.caption.weight(.bold)).tracking(1).foregroundStyle(Fieldwork.blue)
      HStack(spacing: 14) {
        ClarityRing(fraction: info?.progress ?? 0, size: 62)
        VStack(alignment: .leading, spacing: 3) {
          if let job = info?.job, !job.isEmpty { Text(job).font(.caption.weight(.semibold)).foregroundStyle(Fieldwork.secondary) }
          Text(h.name).font(.title3.weight(.bold)).foregroundStyle(Fieldwork.ink).lineLimit(2)
          Text(info?.next ?? "").font(.subheadline).foregroundStyle(Fieldwork.secondary)
        }
        Spacer(minLength: 0)
      }
      HStack(spacing: 10) {
        Button { path = [h.id] } label: {
          Text("Open site").font(.body.weight(.bold)).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(.white).background(Fieldwork.navy, in: RoundedRectangle(cornerRadius: 12))
        }
        Button { startCapture(houseID: h.id, zoneID: nil, newZone: nil) } label: {
          Label("Scan now", systemImage: "viewfinder").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(Fieldwork.ink).background(Fieldwork.rule, in: RoundedRectangle(cornerRadius: 12))
        }
        .disabled(!CaptureController.isSupported)
      }
      .buttonStyle(.plain)
    }
    .padding(16)
    .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Fieldwork.blue.opacity(0.45), lineWidth: 1))
  }

  var body: some View {
    NavigationStack(path: $path) {
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          homeHeader
          LazyVStack(alignment: .leading, spacing: 12) {
            if houses.isEmpty {
              VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "building.2").font(.system(size: 48, weight: .light)).foregroundStyle(Fieldwork.navy)
                Text("Start with your first site.").font(.title2.bold())
                Text("Tap New site, fill in the job number and site name, then scan the first area. Scans and photos stay saved on this iPhone.")
                  .foregroundStyle(Fieldwork.secondary)
              }.padding(20).frame(maxWidth: .infinity, alignment: .leading).clarityCard()
            } else {
              if query.isEmpty, let first = houses.first { carryOn(first) }
              ClaritySectionLabel(text: query.isEmpty ? "All sites · \(houses.count)" : "Found · \(shownHouses.count)")
              if shownHouses.isEmpty {
                Text("No site matches \"\(query)\".").foregroundStyle(Fieldwork.secondary).padding(.vertical, 8)
              }
              ForEach(Array(shownHouses.enumerated()), id: \.element.id) { i, house in
                NavigationLink(value: house.id) {
                  SiteCard(house: house, info: siteInfo[house.id], big: false)
                }.buttonStyle(.plain)
                .contextMenu {
                  Button("Delete site", systemImage: "trash", role: .destructive) { deleting = house }
                }
              }
            }
            if !CaptureController.isSupported {
              Text("This device has no LiDAR, so it can't scan areas. Everything else works: site register, equipment, photos, sketches, walk videos, report and Send to office.")
                .font(.footnote).foregroundStyle(Fieldwork.secondary).padding(.vertical, 12)
            }
          }.padding(16).padding(.bottom, 8)
        }
      }
      .disabled(working)
      .overlay { if working { ProgressView("Preparing…").padding(24).background(Fieldwork.paper, in: RoundedRectangle(cornerRadius: 12)) } }
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button { importing = true } label: { Image(systemName: "square.and.arrow.down").frame(width: 44, height: 44) }
            .accessibilityLabel("Import area folder").disabled(working)
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button { sunMode.toggle() } label: { Image(systemName: sunMode ? "moon.fill" : "sun.max.fill").frame(width: 44, height: 44) }
            .accessibilityLabel(sunMode ? "Dark mode" : "Sun mode (bright light)")
        }
        ToolbarItem(placement: .topBarTrailing) {
          NavigationLink { AppHelpScreen() } label: { Image(systemName: "questionmark.circle").frame(width: 44, height: 44) }.accessibilityLabel("Help and privacy")
        }
        ToolbarItem(placement: .topBarTrailing) {
          NavigationLink { SettingsScreen() } label: { Image(systemName: "gearshape").frame(width: 44, height: 44) }.accessibilityLabel("Settings")
        }
      }
      .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
        switch result {
        case .success(let url): importFolder(url)
        case .failure(let e): error = e.localizedDescription
        }
      }
      .background(Fieldwork.paper).foregroundStyle(Fieldwork.ink)
      .navigationTitle("").navigationBarTitleDisplayMode(.inline)
      .clarityNavyBar()
      .safeAreaInset(edge: .bottom) {
        Button {
          newName = houses.isEmpty ? "" : ""
          naming = true
        } label: { Label("New site", systemImage: "plus") }
          .buttonStyle(FieldworkButtonStyle())
          .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 10).background(Fieldwork.paper)
      }
      .navigationDestination(for: String.self) { id in
        HouseScreen(houseID: id, generation: generation, onCapture: startCapture, onGone: { path.removeAll() })
      }
      .onAppear { reload(); OfficeQueue.shared.start() }
      .alert("Something went wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
        Button("OK") { error = nil }
        if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
          Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
          }
        }
      } message: {
        Text(error ?? "")
      }
      .alert("New site", isPresented: $naming) {
        TextField("Job number and site name", text: $newName)
        Button("Create site", action: createHouse)
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("e.g. J2616 - Modderfontein. Then fill in the Site register and record the walk-around video before scanning.")
      }
      .confirmationDialog("Delete \(deleting?.name ?? "site")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
        Button("Delete site and all its scans", role: .destructive) {
          if let h = deleting {
            do { try h.delete() } catch { self.error = error.localizedDescription }
          }
          deleting = nil
          reload()
        }
      } message: {
        Text("This removes every session, photo and mesh of this site from the phone.")
      }
      .fullScreenCover(item: $capture, onDismiss: captureClosed) { controller in
        CaptureScreen(controller: controller) { capture = nil }
      }
    }
    .tint(Fieldwork.blue)
    .preferredColorScheme(sunMode ? .light : .dark)
  }

  private func reload() {
    // most recently scanned site first
    houses = HouseProject.all().sorted {
      ($0.sessions.map(\.startedAt).max() ?? .distantPast) > ($1.sessions.map(\.startedAt).max() ?? .distantPast)
    }
    var info: [String: SiteCardInfo] = [:]
    for h in houses {
      let site = SiteIO.load(h.url)
      var i = SiteCardInfo(job: site.jobNumber, items: site.items.count, backup: SiteBackup.status(h))
      i.open = StillNeededFile.load(h.url).filter { $0.status == "open" }.count
      i.labels = SiteLabelsFile.load(h.url).count
      i.sent = OfficeQueue.shared.sent[h.id]
      i.scanned = !h.rooms.isEmpty
      info[h.id] = i
    }
    siteInfo = info
    // `-house <id>`: open that house directly (screenshots, debugging)
    let args = ProcessInfo.processInfo.arguments
    if path.isEmpty, !openedFromArgs, let i = args.firstIndex(of: "-house"), i + 1 < args.count {
      openedFromArgs = true
      path = [args[i + 1]]
    }
  }

  private func captureClosed() {
    generation += 1
    reload()
  }

  private func createHouse() {
    guard !working else { return }
    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    working = true
    Task {
      defer { working = false }
      do {
        var house = try HouseProject.create(name: name.isEmpty ? "Site" : name)
        _ = house.addZone(named: "Zone 1")
        try house.save()
        reload()
        // open the site screen only: scanning starts from "Scan a room" when you're ready
        path = [house.id]
      } catch { self.error = error.localizedDescription }
    }
  }

  private func startCapture(houseID: String, zoneID: String?, newZone: String?, roomID: String? = nil) {
    guard !working else { return }
    working = true
    Task {
      defer { working = false }
      do {
        try await CaptureReadiness.prepare()
        capture = try CaptureController.start(houseID: houseID, zoneID: zoneID, newZone: newZone)
        if let roomID, let room = try HouseProject.load(id: houseID).rooms.first(where: { $0.id == roomID }) {
          capture?.selectedRoomID = room.id
          capture?.roomName = room.name
        }
      } catch { self.error = error.localizedDescription }
    }
  }

  private func importFolder(_ url: URL) {
    guard !working else { return }
    working = true
    Task {
      defer { working = false }
      let access = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() } }
      do {
        let id = try await Task.detached(priority: .userInitiated) { try ScanImport.importFolder(url) }.value
        reload(); path = [id]
      } catch { self.error = error.localizedDescription }
    }
  }


}

struct SiteCardInfo {
  var job: String
  var items: Int
  var backup: (text: String, ok: Bool)
  /// build 44: open "Still needed" lines (as last saved), labels, last sent to the office
  var open: Int = 0
  var labels: Int = 0
  var sent: Date? = nil
  var scanned = false

  /// Scan → Label → Still needed → Send, as a fraction
  var progress: Double {
    var n = 0
    if scanned { n += 1 }
    if labels > 0 || items > 0 { n += 1 }
    if scanned && open == 0 { n += 1 }
    if sent != nil { n += 1 }
    return Double(n) / 4
  }
  var next: String {
    if !scanned { return "Next: scan the first area" }
    if labels == 0 && items == 0 { return "Next: label what you scanned" }
    if open > 0 { return "Next: \(open) still needed" }
    if sent == nil { return "Next: send to office" }
    return "Sent \(sent!.formatted(.dateTime.day().month(.abbreviated).hour().minute()))"
  }
}

/// ring with a percentage in the middle
struct ClarityRing: View {
  let fraction: Double
  var size: CGFloat = 48
  var body: some View {
    ZStack {
      Circle().stroke(Fieldwork.rule, lineWidth: size / 9)
      Circle().trim(from: 0, to: max(0.001, fraction)).stroke(fraction >= 1 ? Fieldwork.green : Fieldwork.blue, style: StrokeStyle(lineWidth: size / 9, lineCap: .round))
        .rotationEffect(.degrees(-90))
      Text("\(Int((fraction * 100).rounded()))%").font(.system(size: size * 0.26, weight: .bold)).monospacedDigit().foregroundStyle(Fieldwork.ink)
    }
    .frame(width: size, height: size)
    .accessibilityLabel("\(Int(fraction * 100)) percent done")
  }
}

/// one site on the home screen: the latest one big with its 3D thumbnail, the rest as rows
private struct SiteCard: View {
  let house: HouseProject
  let info: SiteCardInfo?
  let big: Bool

  var body: some View {
    Group {
      if big {
        VStack(alignment: .leading, spacing: 0) {
          ZStack(alignment: .bottomLeading) {
            thumbnail.frame(height: 130).frame(maxWidth: .infinity).background(Fieldwork.rule.opacity(0.6))
            if let job = info?.job, !job.isEmpty {
              Text(job).font(.caption.weight(.bold)).foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Fieldwork.navy, in: RoundedRectangle(cornerRadius: 6)).padding(10)
            }
          }
          VStack(alignment: .leading, spacing: 5) {
            Text(house.name).font(.title3.weight(.bold)).foregroundStyle(Fieldwork.ink)
            Text(summary).font(.subheadline).foregroundStyle(Fieldwork.secondary)
            backupLine
          }.padding(14)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clarityCard()
      } else {
        HStack(spacing: 12) {
          ClarityRing(fraction: info?.progress ?? 0, size: 46)
          VStack(alignment: .leading, spacing: 3) {
            if let job = info?.job, !job.isEmpty {
              Text(job).font(.caption.weight(.bold)).foregroundStyle(Fieldwork.blue)
            }
            Text(house.name).font(.headline).foregroundStyle(Fieldwork.ink).lineLimit(2)
            Text(summary).font(.footnote).foregroundStyle(Fieldwork.secondary).lineLimit(1)
            backupLine
          }
          Spacer(minLength: 4)
          badge
          Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Fieldwork.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .clarityCard()
      }
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var thumbnail: some View {
    if let active = house.rooms.first?.active, let session = house.session(active.session) {
      FieldworkThumbnail(folder: house.bundle(for: session).url, index: active.index)
    } else {
      Image(systemName: "building.2").font(.title2).foregroundStyle(Fieldwork.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  @ViewBuilder private var badge: some View {
    if let i = info {
      let (t, c): (String, Color) = i.open > 0 ? ("\(i.open) open", Fieldwork.amber) : i.sent != nil ? ("Sent", Fieldwork.green) : i.scanned ? ("Not sent", Fieldwork.red) : ("New", Fieldwork.secondary)
      Text(t).font(.caption.weight(.bold)).foregroundStyle(c)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .overlay(Capsule().strokeBorder(c, lineWidth: 1))
        .fixedSize()
    }
  }

  @ViewBuilder private var backupLine: some View {
    if let b = info?.backup {
      Label(b.text, systemImage: b.ok ? "checkmark.icloud" : "exclamationmark.icloud")
        .font(.footnote).foregroundStyle(b.ok ? Fieldwork.green : Fieldwork.amber).lineLimit(1)
    }
  }

  private var summary: String {
    let rooms = house.rooms.count
    var s = "\(rooms) area\(rooms == 1 ? "" : "s")"
    if let n = info?.items, n > 0 { s += " · \(n) item\(n == 1 ? "" : "s")" }
    if let last = house.sessions.map(\.startedAt).max() { s += " · last scan \(last.formatted(.dateTime.day().month(.abbreviated)))" }
    return s
  }
}

struct ShareSheet: UIViewControllerRepresentable {
  let items: [Any]
  func makeCoordinator() -> [URL] { items.compactMap { $0 as? URL } }
  static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: [URL]) {
    for url in coordinator { FolderZipper.removeArchive(url) }
  }
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }
  func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

extension URL: @retroactive Identifiable {
  public var id: String { absoluteString }
}

extension CaptureController: Identifiable {}

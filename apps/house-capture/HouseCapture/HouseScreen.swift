import SwiftUI

/// The 3D viewers (HouseViewer.swift), in one place
enum HousePreviews {
  static func house(_ house: HouseProject) -> some View { HouseViewer(house: house) }
  static func session(_ house: HouseProject, _ session: HouseProject.Session) -> some View { SessionViewer(house: house, session: session) }
}

/// the bar at the bottom of a site: Site · Equipment · Measure · Video · Report (Brendan chose this, 7 Dec 2026)
enum SiteTab: String, CaseIterable, Identifiable {
  case site, equipment, measure, video, report
  var id: String { rawValue }
  var title: String {
    switch self {
    case .site: return "Site"
    case .equipment: return "Register"
    case .measure: return "Measure"
    case .video: return "Video"
    case .report: return "Report"
    }
  }
  var symbol: String {
    switch self {
    case .site: return "house"
    case .equipment: return "shippingbox"
    case .measure: return "ruler"
    case .video: return "video"
    case .report: return "doc.text"
    }
  }
  var part: SiteHubPart {
    switch self {
    case .site: return .all
    case .equipment: return .equipment
    case .measure: return .measure
    case .video: return .video
    case .report: return .report
    }
  }
}

/// One house: its areas (zones) with their rooms and scan history, its sessions, and the
/// buttons to continue scanning, start a new area, preview and share.
struct HouseScreen: View {
  let houseID: String
  /// changes when a capture closes
  let generation: Int
  let onCapture: (_ houseID: String, _ zoneID: String?, _ newZone: String?, _ roomID: String?) -> Void
  let onGone: () -> Void

  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var house: HouseProject?
  /// session id → its manifest (room coverage etc.), loaded off main
  @State private var manifests: [String: Manifest] = [:]
  @State private var renaming: HouseProject.Room?
  @State private var newRoomName = ""
  @State private var permanentRoomID: String?
  @State private var deletingRoom: HouseProject.Room?
  @State private var sharing: URL?
  @State private var busy: String?
  @State private var error: String?
  @State private var deletingSession: HouseProject.Session?
  @State private var backingUp: URL?
  @State private var scanningObject = false
  @State private var backup: (text: String, ok: Bool) = ("", true)
  /// the site register (job number, items, videos) and the before-you-leave list, for the dashboard
  @State private var siteStore: SiteStore?
  @State private var checklist: [ChecklistItem] = []
  @State private var pipeCount: Int?
  @State private var tab: SiteTab = .site

  var body: some View {
    Group {
      if let house {
        if tab == .site {
          list(house)
        } else {
          SiteHubScreen(house: house, part: tab.part).id(tab)
        }
      } else {
        ProgressView()
      }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if house != nil { tabBar }
    }
    .onChange(of: tab) { _, t in if t == .site { reload() } }
    .disabled(busy != nil)
    .background(Fieldwork.paper)
    .tint(Fieldwork.blue)
    .foregroundStyle(Fieldwork.ink)
    .navigationTitle(tab == .site ? "" : tab.title)
    .clarityNavyBar()
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        if let house {
          Menu {
            Button("Back up site to Files", systemImage: "externaldrive.badge.checkmark") { backUp(house) }
            Button("Share whole site", systemImage: "square.and.arrow.up") { share(house.url, name: house.name) }
            NavigationLink("Preview site in 3D") { HousePreviews.house(house) }
          } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }.accessibilityLabel("Site options")
        }
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .onAppear(perform: reload)
    .onChange(of: generation) { _, _ in reload() }
    .overlay {
      if let busy {
        ProgressView(busy)
          .padding(24)
          .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
      }
    }
    .alert("Something went wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
      Button("OK") { error = nil }
    } message: {
      Text(error ?? "")
    }
    .confirmationDialog("Move area to Recently Deleted?", isPresented: Binding(get: { deletingRoom != nil }, set: { if !$0 { deletingRoom = nil } }), titleVisibility: .visible) {
      Button("Delete area", role: .destructive) {
        if let room = deletingRoom {
          do { try HouseProject.moveRoomToTrash(houseID: houseID, roomID: room.id) }
          catch { self.error = error.localizedDescription }
          reload()
        }
        deletingRoom = nil
      }
    } message: {
      Text("You can restore this area and its scans from Recently Deleted. Nothing is erased yet.")
    }
    .confirmationDialog("Delete this session?", isPresented: Binding(get: { deletingSession != nil }, set: { if !$0 { deletingSession = nil } }), titleVisibility: .visible) {
      Button("Delete session", role: .destructive) {
        if let s = deletingSession { delete(s) }
        deletingSession = nil
      }
    } message: {
      Text("Its areas go back to their previous scans (areas with no other scan disappear). Photos, meshes and depth of this session are deleted.")
    }
    .alert("Rename area", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Area name", text: $newRoomName)
      Button("Save") { if let room = renaming { perform { try HouseProject.renameRoom(houseID: houseID, roomID: room.id, name: newRoomName) } }; renaming = nil }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
    .confirmationDialog("Permanently delete this area?", isPresented: Binding(get: { permanentRoomID != nil }, set: { if !$0 { permanentRoomID = nil } }), titleVisibility: .visible) {
      Button("Delete permanently", role: .destructive) {
        if let id = permanentRoomID { perform { try HouseProject.permanentlyDeleteRoom(houseID: houseID, roomID: id) } }
        permanentRoomID = nil
      }
    } message: { Text("This cannot be undone. Shared recordings needed by other areas are kept.") }
    .sheet(item: $sharing) { url in ShareSheet(items: [url]) }
    .sheet(isPresented: $scanningObject) { if let house { ScanObjectScreen(house: house) } }
    .sheet(item: $backingUp) { url in
      FolderExporter(url: url) { ok in
        if ok, let house { SiteBackup.markDone(house) }
        backingUp = nil
        reload()
      }.ignoresSafeArea()
    }
  }

  // MARK: sections

  private func list(_ house: HouseProject) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        siteHeader(house)
        LazyVStack(alignment: .leading, spacing: 14) {
          stepsCard(house)
          checklistCard(house)
          HStack(spacing: 10) {
            Button { onCapture(house.id, nil, nil, nil) } label: {
              ClarityTileLabel(title: "Scan an area", systemImage: "viewfinder")
            }.buttonStyle(ClarityTileButtonStyle()).disabled(!CaptureController.isSupported)
            Button { scanningObject = true } label: {
              ClarityTileLabel(title: "Scan object", systemImage: "cube.transparent")
            }.buttonStyle(ClarityTileButtonStyle(filled: false))
          }
          if !CaptureController.isSupported {
            Label("No LiDAR on this device: scan the areas with a LiDAR iPhone or iPad. Everything else works here.", systemImage: "info.circle")
              .font(.caption).foregroundStyle(Fieldwork.secondary)
          }
          HStack(spacing: 8) {
            ClarityStat(value: "\(house.rooms.count)", label: "Areas")
            Button { tab = .equipment } label: {
              ClarityStat(value: "\(siteStore?.site.items.count ?? 0)", label: "Items")
            }.buttonStyle(.plain)
            Button { tab = .measure } label: {
              ClarityStat(value: pipeCount.map { "\($0)" } ?? "–", label: "Pipes")
            }.buttonStyle(.plain)
            Button { tab = .video } label: {
              ClarityStat(value: "\(siteStore?.site.videos.count ?? 0)", label: "Videos")
            }.buttonStyle(.plain)
          }

          ClaritySectionLabel(text: "Areas").padding(.top, 4)
          if house.rooms.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
              Image(systemName: "viewfinder").font(.system(size: 36, weight: .light)).foregroundStyle(Fieldwork.navy)
              Text("Every area starts here.").font(.title3.bold())
              Text("Scan an area to save its shape, details and photos. Add the rest of the site whenever you're ready.")
                .foregroundStyle(Fieldwork.secondary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading).clarityCard()
          } else {
            VStack(spacing: 0) {
              ForEach(Array(house.rooms.enumerated()), id: \.element.id) { number, room in
                NavigationLink {
                  FieldworkRoomScreen(houseID: house.id, roomID: room.id, generation: generation, onCapture: onCapture)
                } label: {
                  roomRow(house, room, number: number + 1)
                }.buttonStyle(.plain)
                .contextMenu {
                  Button("Rename", systemImage: "pencil") { newRoomName = room.name; renaming = room }
                  Button("Delete area", systemImage: "trash", role: .destructive) { deletingRoom = room }
                }
                if number < house.rooms.count - 1 { Divider().padding(.leading, 90) }
              }
            }.clarityCard()
          }
          if !house.sessions.isEmpty {
            DisclosureGroup {
              VStack(alignment: .leading, spacing: 18) {
                ForEach(house.sessions.sorted { $0.startedAt > $1.startedAt }) { session in
                  sessionRow(house, session)
                  FieldworkRule()
                }
              }.padding(.top, 14)
            } label: {
              Label("Sessions · \(house.sessions.count)", systemImage: "square.stack.3d.up")
                .font(.subheadline).foregroundStyle(Fieldwork.secondary)
            }.padding(14).clarityCard()
          }
          if !house.deletedRooms.isEmpty {
            DisclosureGroup {
              ForEach(house.deletedRooms) { entry in
                VStack(alignment: .leading, spacing: 12) {
                  Text(entry.room.name).font(.headline)
                  ViewThatFits(in: .horizontal) {
                    HStack { trashActions(entry.id) }
                    VStack(alignment: .leading) { trashActions(entry.id) }
                  }
                }.padding(.vertical, 10)
              }
            } label: {
              Label("Recently Deleted", systemImage: "trash").font(.subheadline).foregroundStyle(Fieldwork.secondary)
            }.padding(14).clarityCard()
          }
        }.padding(16).padding(.bottom, 12)
      }
    }
  }

  private var tabBar: some View {
    HStack(spacing: 0) {
      ForEach(SiteTab.allCases) { t in
        Button { tab = t } label: {
          VStack(spacing: 3) {
            Image(systemName: tab == t && t != .measure ? t.symbol + ".fill" : t.symbol)
              .font(.system(size: 20, weight: tab == t ? .semibold : .regular))
            Text(t.title).font(.caption2.weight(tab == t ? .bold : .regular))
          }
          .foregroundStyle(tab == t ? Fieldwork.navy : Fieldwork.secondary)
          .frame(maxWidth: .infinity, minHeight: 50)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(t.title)
        .accessibilityAddTraits(tab == t ? .isSelected : [])
      }
    }
    .padding(.top, 4)
    .background(Fieldwork.card.ignoresSafeArea(edges: .bottom))
    .overlay(alignment: .top) { Rectangle().fill(Fieldwork.rule).frame(height: 0.5) }
  }

  /// navy block: job, site name, backup and datum
  private func siteHeader(_ house: HouseProject) -> some View {
    let site = siteStore?.site
    let eyebrow = [site?.jobNumber ?? "", site?.client ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    return VStack(alignment: .leading, spacing: 10) {
      if !eyebrow.isEmpty {
        Text(eyebrow.uppercased()).font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(Fieldwork.headerText)
      }
      Text(house.name).font(.title.weight(.bold)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { headerChips(house, site) }
        VStack(alignment: .leading, spacing: 6) { headerChips(house, site) }
      }
    }
    .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 20)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Fieldwork.header)
  }

  @ViewBuilder private func headerChips(_ house: HouseProject, _ site: SiteFile?) -> some View {
    Button { backUp(house) } label: {
      ClarityChip(text: backup.text, systemImage: backup.ok ? "checkmark.icloud" : "exclamationmark.icloud",
                  tint: backup.ok ? Fieldwork.mint : Color.orange)
    }.buttonStyle(.plain).accessibilityHint("Back up the site to Files")
    if let d = site?.datumName, !d.isEmpty {
      ClarityChip(text: d, systemImage: "ruler")
    }
  }

  /// "Before you leave": how much of the checklist is done and what is still missing
  /// build 44: the site in four steps, each with its live count; the first one not done is blue
  @ViewBuilder private func stepsCard(_ house: HouseProject) -> some View {
    let labels = SiteLabelsFile.load(house.url)
    let open = StillNeededFile.load(house.url).filter { $0.status == "open" }.count
    let sent = OfficeQueue.shared.sent[house.id]
    let items = siteStore?.site.items.count ?? 0
    let unlabelled = StillNeededFile.load(house.url).filter { $0.status == "open" && $0.rule == 5 }.count
    let missingTape = labels.filter { !$0.missingTape.isEmpty }.count
    let done = [!house.rooms.isEmpty, !labels.isEmpty || items > 0, !house.rooms.isEmpty && open == 0, sent != nil]
    let current = done.firstIndex(of: false)
    VStack(spacing: 0) {
      Button { onCapture(house.id, nil, nil, nil) } label: {
        stepRow(1, "Scan", house.rooms.isEmpty ? "No areas yet" : "\(house.rooms.count) area\(house.rooms.count == 1 ? "" : "s") · \(house.sessions.count) scan\(house.sessions.count == 1 ? "" : "s")", done[0], current == 0)
      }.disabled(!CaptureController.isSupported)
      Divider().overlay(Fieldwork.rule)
      NavigationLink { if let siteStore { StillNeededScreen(house: house, store: siteStore) } } label: {
        stepRow(2, "Label & tape", "\(labels.count) labelled" + (unlabelled > 0 ? " · \(unlabelled) unlabelled" : "") + (missingTape > 0 ? " · \(missingTape) tape missing" : ""), done[1], current == 1)
      }
      Divider().overlay(Fieldwork.rule)
      NavigationLink { if let siteStore { StillNeededScreen(house: house, store: siteStore) } } label: {
        stepRow(3, "Still needed", open == 0 ? "Nothing open" : "\(open) open", done[2], current == 2)
      }
      Divider().overlay(Fieldwork.rule)
      Button { tab = .report } label: {
        stepRow(4, "Send to office", sent.map { "Last sent \($0.formatted(.dateTime.day().month(.abbreviated).hour().minute()))" } ?? "Not sent yet", done[3], current == 3)
      }
    }
    .buttonStyle(.plain)
    .clarityCard()
  }

  private func stepRow(_ n: Int, _ title: String, _ sub: String, _ done: Bool, _ now: Bool) -> some View {
    HStack(spacing: 12) {
      ZStack {
        Circle().fill(done ? Fieldwork.green : now ? Fieldwork.navy : Fieldwork.rule)
        if done { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.white) }
        else { Text("\(n)").font(.subheadline.weight(.bold)).foregroundStyle(now ? .white : Fieldwork.secondary) }
      }.frame(width: 32, height: 32)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline).foregroundStyle(Fieldwork.ink)
        Text(sub).font(.footnote).foregroundStyle(Fieldwork.secondary).lineLimit(1)
      }
      Spacer(minLength: 4)
      Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Fieldwork.secondary)
    }
    .padding(.horizontal, 14).frame(minHeight: 60)
    .contentShape(Rectangle())
  }

  @ViewBuilder private func checklistCard(_ house: HouseProject) -> some View {
    let done = checklist.filter(\.done).count
    let todo = checklist.filter { !$0.done }.map(\.title)
    let card = VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        Text("Before you leave").font(.headline).foregroundStyle(Fieldwork.ink)
        Spacer()
        Text(checklist.isEmpty ? "…" : "\(done) of \(checklist.count)").font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.navy)
        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Fieldwork.secondary)
      }
      ClarityProgressBar(fraction: checklist.isEmpty ? 0 : Double(done) / Double(checklist.count),
                         tint: todo.isEmpty ? Fieldwork.green : Fieldwork.navy)
      if !checklist.isEmpty {
        Text(todo.isEmpty ? "Everything on the list is done." :
             "Still to do: " + todo.prefix(3).joined(separator: " · ") + (todo.count > 3 ? " · \(todo.count - 3) more" : ""))
          .font(.subheadline).foregroundStyle(todo.isEmpty ? Fieldwork.green : Fieldwork.secondary)
          .multilineTextAlignment(.leading)
      }
    }
    .padding(16).frame(maxWidth: .infinity, alignment: .leading).clarityCard()
    if let store = siteStore {
      NavigationLink { SiteChecklistScreen(house: house, store: store) } label: { card }.buttonStyle(.plain)
    } else {
      card
    }
  }

  @ViewBuilder private func trashActions(_ id: String) -> some View {
    Button("Restore") { perform { try HouseProject.restoreRoom(houseID: houseID, roomID: id) } }.buttonStyle(.bordered)
    Button("Delete permanently", role: .destructive) { permanentRoomID = id }.buttonStyle(.bordered)
  }

  private func roomRow(_ house: HouseProject, _ room: HouseProject.Room, number: Int) -> some View {
    let folder = room.active.flatMap { house.session($0.session) }.map { house.bundle(for: $0).url }
    return HStack(spacing: 12) {
      FieldworkThumbnail(folder: folder, index: room.active?.index ?? 0)
        .frame(width: 64, height: 52).background(Fieldwork.rule.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      roomLabel(room, number: number).frame(maxWidth: .infinity, alignment: .leading)
      Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Fieldwork.secondary)
    }
    .padding(.horizontal, 14).padding(.vertical, 10)
    .contentShape(Rectangle())
  }

  private func roomLabel(_ room: HouseProject.Room, number: Int) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(room.name).font(.headline).foregroundStyle(Fieldwork.ink)
      if let active = room.active {
        if let detail = record(active)?.photographedPercent {
          Text("\(detail)% photographed").font(.subheadline.weight(.medium))
            .foregroundStyle(detail >= 85 ? Fieldwork.green : Fieldwork.amber)
        }
        Text(active.capturedAt.formatted(.dateTime.day().month(.abbreviated).year()))
          .font(.caption).foregroundStyle(Fieldwork.secondary)
      }
    }
  }

  private func sessionRow(_ house: HouseProject, _ s: HouseProject.Session) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(s.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.body)
        Spacer()
        AlignmentBadge(alignment: s.alignment)
      }
      let names = s.rooms.compactMap { i in manifests[s.id]?.rooms.first { $0.index == i }?.name ?? "Area \(i + 1)" }
      Text("\(names.isEmpty ? "no areas" : names.joined(separator: ", "))\(s.endedAt == nil ? " · incomplete" : "")")
        .font(.footnote)
        .foregroundStyle(s.endedAt == nil ? .orange : .secondary)
      HStack {
        if !s.rooms.isEmpty {
          NavigationLink {
            HousePreviews.session(house, s)
          } label: {
            Label("Preview", systemImage: "cube")
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
        Button {
          share(house.bundle(for: s).url, name: "\(house.name) \(s.id)")
        } label: {
          Label("Share", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        Spacer()
        Button(role: .destructive) { deletingSession = s } label: {
          Image(systemName: "trash").frame(width: 44, height: 44)
        }.accessibilityLabel("Delete session")
      }
    }
    .padding(.vertical, 2)
  }

  // MARK: helpers

  private func perform(_ action: () throws -> Void) {
    do { try action(); reload() } catch { self.error = error.localizedDescription }
  }

  private func record(_ ref: HouseProject.RoomRef) -> RoomRecord? {
    manifests[ref.session]?.rooms.first { $0.index == ref.index }
  }

  private func reload() {
    guard let h = try? HouseProject.load(id: houseID) else {
      if FileManager.default.fileExists(atPath: HouseProject.url(forHouse: houseID).path) {
        error = "Couldn't read house.json."
      } else {
        onGone()
      }
      return
    }
    house = h
    backup = SiteBackup.status(h)
    let store = SiteStore.shared(houseURL: h.url, fallbackName: h.name)
    store.reload()
    siteStore = store
    let site = store.site
    let snapshot = h
    Task.detached(priority: .userInitiated) {
      var out: [String: Manifest] = [:]
      for s in snapshot.sessions { out[s.id] = snapshot.bundle(for: s).manifest }
      let loaded = out
      await MainActor.run { manifests = loaded }
      let list = SiteChecklist.make(house: snapshot, site: site)
      await MainActor.run { checklist = list }
      let pipes = SitePipes.list(house: snapshot).count
      await MainActor.run { pipeCount = pipes }
    }
  }

  private func delete(_ s: HouseProject.Session) {
    do {
      try HouseProject.deleteSession(houseID: houseID, sessionID: s.id)
    } catch {
      self.error = error.localizedDescription
    }
    reload()
  }

  /// zip the whole site and let the user pick where it goes (OneDrive, iCloud Drive, On My iPhone)
  private func backUp(_ house: HouseProject) {
    busy = "Zipping the site…"
    let folder = house.url
    let stamp = Date().formatted(.iso8601.year().month().day())
    let name = "\(house.name) backup \(stamp)"
    Task.detached {
      let result = Result { try FolderZipper.zip(folder, name: name) }
      await MainActor.run {
        busy = nil
        switch result {
        case .success(let url): backingUp = url
        case .failure(let err): error = err.localizedDescription
        }
      }
    }
  }

  private func share(_ folder: URL, name: String) {
    busy = "Zipping…"
    Task.detached {
      let result = Result { try FolderZipper.zip(folder, name: name) }
      await MainActor.run {
        busy = nil
        switch result {
        case .success(let url): sharing = url
        case .failure(let err): error = err.localizedDescription
        }
      }
    }
  }
}

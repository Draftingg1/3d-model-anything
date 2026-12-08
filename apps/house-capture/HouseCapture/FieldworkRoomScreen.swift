import SwiftUI
import UIKit

struct FieldworkRoomScreen: View {
  let houseID: String
  let roomID: String
  let generation: Int
  let onCapture: (String, String?, String?, String?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var house: HouseProject?
  @State private var manifests: [String: Manifest] = [:]
  @State private var sharing: URL?
  @State private var busy = false
  @State private var error: String?
  @State private var renaming = false
  @State private var name = ""
  @State private var deleting = false
  @State private var deletingScan: HouseProject.RoomRef?
  @State private var historyOpen = false
  @State private var sharpening = false
  @State private var sharpenText = ""
  @State private var sharpenFraction = 0.0
  @State private var sharpenTick = 0
  @State private var sharpenDone: String?
  @State private var sharpenFlag = CancelFlag()
  @State private var undoing = false
  @State private var buildingFine: Double?
  private var room: HouseProject.Room? { house?.rooms.first { $0.id == roomID } }

  var body: some View {
    ScrollView {
      if let house, let room {
        VStack(alignment: .leading, spacing: 22) {
          VStack(alignment: .leading, spacing: 8) {
            Text("AREA").font(.caption.weight(.semibold)).tracking(1).foregroundStyle(Fieldwork.headerText)
            Text(room.name).font(.title.weight(.bold)).foregroundStyle(.white)
            HStack(spacing: 8) {
              if let active = room.active {
                ClarityChip(text: "Scanned " + active.capturedAt.formatted(date: .abbreviated, time: .shortened), systemImage: "checkmark.circle.fill", tint: Fieldwork.mint)
              } else {
                ClarityChip(text: "Not scanned yet", systemImage: "circle.dashed")
              }
              ClarityChip(text: "\(room.history.count) scan\(room.history.count == 1 ? "" : "s")", systemImage: "clock")
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(18)
          .background(Fieldwork.navy, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
          if let active = room.active, let session = house.session(active.session) {
            FieldworkRoomPreview(source: source(house, room, session, active))
              .id("\(active.session)/\(active.index)/\(sharpenTick)")
              .padding(12).clarityCard()
            let record = manifests[active.session]?.rooms.first { $0.index == active.index }
            HStack(spacing: 10) {
              ClarityStat(value: record?.photographedPercent.map { "\($0)%" } ?? "—", label: "photo detail")
              ClarityStat(value: record?.detailPhotos.map(String.init) ?? "—", label: "detail photos")
              ClarityStat(value: "\(room.history.count)", label: "scans")
            }
            VStack(spacing: 10) {
              HStack(spacing: 10) {
                Button { onCapture(house.id, room.zone, nil, room.id) } label: {
                  ClarityTileLabel(title: "Continue scanning", systemImage: "viewfinder")
                }.buttonStyle(ClarityTileButtonStyle()).disabled(!CaptureController.isSupported || busy)
                Button { share(house.bundle(for: session), active.index, room.name) } label: {
                  ClarityTileLabel(title: busy ? "Preparing…" : "Share area", systemImage: "square.and.arrow.up")
                }.buttonStyle(ClarityTileButtonStyle(filled: false)).disabled(busy)
              }
              Text("Start in this area so the phone can recognize your surroundings.")
                .font(.caption).foregroundStyle(Fieldwork.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            sharpenCard(house.bundle(for: session), active.index)
            VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup(isExpanded: $historyOpen) {
              history(house, room)
            } label: {
              Label {
                VStack(alignment: .leading, spacing: 4) {
                  Text("Scan history").foregroundStyle(Fieldwork.ink)
                  Text("\(room.history.count) saved scan\(room.history.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(Fieldwork.secondary)
                }
              } icon: { Image(systemName: "clock").foregroundStyle(Fieldwork.secondary).frame(width: 28) }
            }.padding(.vertical, 4)
            FieldworkRule()
            NavigationLink {
              RoomConnection(house: house, source: room, onSave: reload)
            } label: { actionRow("Connect area", subtitle: "Match a doorway with another scan", icon: "link") }
            }.padding(.horizontal, 14).padding(.vertical, 6).clarityCard().tint(Fieldwork.blue)
            Text("Photo detail measures useful photography on observed surfaces. It is not the percentage of the area scanned.")
              .font(.caption).foregroundStyle(Fieldwork.secondary)
          } else {
            ContentUnavailableView("No active scan", systemImage: "cube.transparent", description: Text("Scan this area to create its first preview."))
            Button("Scan this area") { onCapture(house.id, room.zone, nil, room.id) }
              .buttonStyle(FieldworkButtonStyle()).disabled(!CaptureController.isSupported)
          }
        }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 32)
      } else { ProgressView().padding(40) }
    }
    .background(Fieldwork.paper).foregroundStyle(Fieldwork.ink)
    .navigationTitle("").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .principal) { FieldworkEyebrow(text: house?.name ?? "3D Model Anything") }
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("Rename area", systemImage: "pencil") { name = room?.name ?? ""; renaming = true }
          Button("Delete area", systemImage: "trash", role: .destructive) { deleting = true }
        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }.accessibilityLabel("Area options")
      }
    }
    .onAppear(perform: reload).onChange(of: generation) { _, _ in reload() }
    .sheet(item: $sharing) { ShareSheet(items: [$0]) }
    .alert("Rename area", isPresented: $renaming) {
      TextField("Area name", text: $name)
      Button("Save") { perform { try HouseProject.renameRoom(houseID: houseID, roomID: roomID, name: name) } }
      Button("Cancel", role: .cancel) {}
    }
    .confirmationDialog("Move area to Recently Deleted?", isPresented: $deleting, titleVisibility: .visible) {
      Button("Delete area", role: .destructive) {
        perform { try HouseProject.moveRoomToTrash(houseID: houseID, roomID: roomID) }
      }
    } message: { Text("You can restore this area and its scans from the site's Recently Deleted section.") }
    .confirmationDialog("Move this scan to Recently Deleted?", isPresented: Binding(get: { deletingScan != nil }, set: { if !$0 { deletingScan = nil } }), titleVisibility: .visible) {
      Button("Delete scan", role: .destructive) {
        if let ref = deletingScan { perform { try HouseProject.deleteScan(houseID: houseID, roomID: roomID, ref: ref) } }
        deletingScan = nil
      }
    }
    .alert("Model sharpened", isPresented: Binding(get: { sharpenDone != nil }, set: { if !$0 { sharpenDone = nil } })) {
      Button("OK") { sharpenDone = nil }
    } message: { Text(sharpenDone ?? "") }
    .confirmationDialog("Go back to the original LiDAR model?", isPresented: $undoing, titleVisibility: .visible) {
      Button("Use the original model", role: .destructive) {
        if let house, let room, let active = room.active, let session = house.session(active.session) {
          perform { try ModelEnhancer.undo(house.bundle(for: session), room: active.index) }
          sharpenTick += 1
        }
      }
    } message: { Text("The sharper model is removed. You can sharpen again at any time.") }
    .alert("Something went wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
      Button("OK") { error = nil }
    } message: { Text(error ?? "") }
  }

  // MARK: AI sharpen

  @ViewBuilder private func sharpenCard(_ bundle: ScanBundle, _ index: Int) -> some View {
    let done = ModelEnhancer.isSharpened(bundle, room: index)
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 12) {
        Image(systemName: "sparkles").font(.title3).foregroundStyle(Fieldwork.blue).frame(width: 28)
        VStack(alignment: .leading, spacing: 3) {
          Text(done ? "Model sharpened with AI" : "Sharpen model (AI)").font(.headline)
          Text(sharpenSummary(bundle, index, done: done)).font(.caption).foregroundStyle(Fieldwork.secondary)
        }
        Spacer(minLength: 0)
      }
      if let f = buildingFine {
        ProgressView(value: f) { Text("Building the fine 3D model from the scan…").font(.caption) }
      } else if sharpening {
        ProgressView(value: sharpenFraction) { Text(sharpenText).font(.caption) }
        Button("Stop", role: .cancel) { sharpenFlag.cancel() }.font(.caption.weight(.semibold))
      } else if !DepthAI.available {
        Text("This build doesn't have the AI depth model. Install the newest build.").font(.caption).foregroundStyle(Fieldwork.red)
      } else {
        HStack(spacing: 10) {
          Button { sharpen(bundle, index) } label: {
            Label(done ? "Sharpen again" : "Sharpen model", systemImage: "wand.and.stars").font(.subheadline.weight(.semibold))
          }.buttonStyle(.borderedProminent).tint(Fieldwork.blue).disabled(busy || buildingFine != nil)
          if done {
            Button("Use original") { undoing = true }.buttonStyle(.bordered).font(.subheadline)
          }
        }
      }
    }
    .padding(14).frame(maxWidth: .infinity, alignment: .leading).clarityCard()
  }

  private func sharpenSummary(_ bundle: ScanBundle, _ index: Int, done: Bool) -> String {
    guard done else {
      return "Uses the photos to add fine detail (grates, rods, flanges, edges) and makes walls and floors flat. A few minutes; keep the app open."
    }
    guard let r = ModelEnhancer.report(bundle, room: index) else { return "Using the sharper model" }
    let walls = r.walls == 1 ? "1 wall" : "\(r.walls) walls"
    let floors = r.floors == 1 ? "1 floor" : "\(r.floors) floors"
    return "\(r.photos) photos · \(walls) and \(floors) made flat · " + r.date.formatted(date: .abbreviated, time: .shortened)
  }

  private func sharpen(_ bundle: ScanBundle, _ index: Int) {
    let flag = CancelFlag()
    sharpenFlag = flag
    sharpening = true; sharpenFraction = 0; sharpenText = "Starting…"
    UIApplication.shared.isIdleTimerDisabled = true
    Task {
      let result = await Task.detached(priority: .userInitiated) { () -> Result<ModelEnhancer.Report, Error> in
        Result {
          try ModelEnhancer.run(bundle: bundle, room: index, progress: { f, t in
            Task { @MainActor in sharpenFraction = f; sharpenText = t }
          }, isCancelled: { flag.isCancelled })
        }
      }.value
      UIApplication.shared.isIdleTimerDisabled = false
      sharpening = false
      switch result {
      case .success(let r):
        sharpenTick += 1
        let took = "\(Int(r.seconds) / 60) min \(Int(r.seconds) % 60) s"
        sharpenDone = "\(r.photos) photos and \(r.depthFrames) LiDAR frames used. \(r.walls) walls and \(r.floors) floors made flat. Took \(took).\n\nThe original is kept: tap Use original to go back."
      case .failure(let e):
        if !(e is CancellationError) { error = e.localizedDescription }
      }
    }
  }

  private func metric(_ value: String, label: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(value).font(.title2.bold()).monospacedDigit()
      Text(label).font(.system(.caption, design: .monospaced)).foregroundStyle(Fieldwork.secondary)
    }
  }
  private func actionRow(_ title: String, subtitle: String, icon: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon).frame(width: 28).font(.title3)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.body)
        Text(subtitle).font(.caption).foregroundStyle(Fieldwork.secondary)
      }
      Spacer(minLength: 0)
      Image(systemName: "chevron.right").font(.caption).foregroundStyle(Fieldwork.secondary)
    }.foregroundStyle(Fieldwork.ink).frame(minHeight: 48).contentShape(Rectangle())
  }
  private func source(_ house: HouseProject, _ room: HouseProject.Room, _ session: HouseProject.Session, _ ref: HouseProject.RoomRef) -> PreviewSource {
    var source = PreviewSource.session(house, session)
    source.title = room.name
    source.rooms = source.rooms.filter { $0.index == ref.index }
    return source
  }
  private func history(_ house: HouseProject, _ room: HouseProject.Room) -> some View {
    VStack(alignment: .leading, spacing: 18) {
      ForEach(Array(room.history.reversed().enumerated()), id: \.offset) { _, ref in
        VStack(alignment: .leading, spacing: 10) {
          Text(ref.capturedAt.formatted(date: .abbreviated, time: .shortened)).font(.subheadline.weight(.semibold))
          if ref == room.active { ClarityTag(text: "Active scan", color: Fieldwork.green) }
          ViewThatFits(in: .horizontal) {
            HStack { versionActions(house, room, ref) }
            VStack(alignment: .leading) { versionActions(house, room, ref) }
          }
        }
        FieldworkRule()
      }
    }.padding(.top, 18)
  }
  @ViewBuilder private func versionActions(_ house: HouseProject, _ room: HouseProject.Room, _ ref: HouseProject.RoomRef) -> some View {
    if let session = house.session(ref.session) {
      NavigationLink("Inspect / compare") { ScanVersionReview(house: house, room: room, ref: ref, session: session) }
        .buttonStyle(.bordered)
    }
    if ref != room.active {
      Button("Use this scan") { perform { _ = try HouseProject.modify(houseID) { $0.setActive(room: roomID, ref) } } }.buttonStyle(.bordered)
    }
    Button(role: .destructive) { deletingScan = ref } label: { Image(systemName: "trash").frame(minWidth: 32, minHeight: 32) }
      .accessibilityLabel("Delete scan from \(ref.capturedAt.formatted())")
  }
  private func reload() {
    do {
      let h = try HouseProject.load(id: houseID)
      guard h.rooms.contains(where: { $0.id == roomID }) else { dismiss(); return }
      house = h
      buildFineIfNeeded(h)
      Task {
        let records = await Task.detached(priority: .utility) { h.sessions.reduce(into: [String: Manifest]()) { $0[$1.id] = h.bundle(for: $1).manifest } }.value
        manifests = records
      }
    } catch { self.error = error.localizedDescription }
  }
  /// since build 35 the fine mesh isn't made during the scan (memory): make it now, once
  private func buildFineIfNeeded(_ h: HouseProject) {
    guard buildingFine == nil, let room = h.rooms.first(where: { $0.id == roomID }), let active = room.active,
          let session = h.session(active.session) else { return }
    let bundle = h.bundle(for: session), index = active.index
    guard ModelEnhancer.needsFineMesh(bundle, room: index) else { return }
    buildingFine = 0
    Task {
      let ok = await Task.detached(priority: .utility) { () -> Bool in
        (try? ModelEnhancer.buildFineMesh(bundle: bundle, room: index, progress: { f in
          Task { @MainActor in if buildingFine != nil { buildingFine = f } }
        })) != nil
      }.value
      buildingFine = nil
      if ok { sharpenTick += 1 }
    }
  }

  private func perform(_ action: () throws -> Void) {
    do { try action(); reload() } catch { self.error = error.localizedDescription }
  }
  private func share(_ bundle: ScanBundle, _ index: Int, _ name: String) {
    busy = true
    Task {
      let result = await Task.detached(priority: .userInitiated) { Result { try bundle.zippedRoom(index: index, name: name) } }.value
      busy = false
      switch result {
      case .success(let url): sharing = url
      case .failure(let err): error = err.localizedDescription
      }
    }
  }
}

private struct FieldworkRoomPreview: View {
  @StateObject private var model: PreviewModel
  @State private var coverage = false
  @State private var expanded = false
  init(source: PreviewSource) { _model = StateObject(wrappedValue: PreviewModel(source: source)) }
  var body: some View {
    VStack(spacing: 12) {
      Picker("Preview style", selection: $coverage) {
        Text("3D").tag(false)
        Text("Photo detail").tag(true)
      }.pickerStyle(.segmented).disabled(model.phase != .ready || !model.styles.contains(.coverage))
      ZStack {
        if !expanded { PreviewSceneView(scene: model.scene) }
        switch model.phase {
        case .loading: ProgressView(model.loadStage).font(.caption).padding().background(Fieldwork.paper.opacity(0.95))
        case .empty(let message): ContentUnavailableView("No preview yet", systemImage: "cube.transparent", description: Text(message))
        case .ready: EmptyView()
        }
      }
      .frame(height: 280).clipped()
      .overlay(FieldworkCorners().stroke(Fieldwork.orange, lineWidth: 1.5).allowsHitTesting(false))
      HStack {
        Text(coverage ? "Green surfaces have useful photos" : "Drag to rotate · pinch to zoom")
          .font(.caption).foregroundStyle(Fieldwork.secondary)
        Spacer()
        Button {
          model.scene.scene.background.contents = UIColor(white: 0.07, alpha: 1)
          model.scene.view.backgroundColor = .black
          expanded = true
        } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44) }
          .accessibilityLabel("Open full screen viewer")
      }
    }
    .onAppear { paperBackground(); model.start() }
    .onDisappear { if !expanded { model.cancelBake() } }
    .onChange(of: coverage) { _, value in model.setStyle(value ? .coverage : .photo) }
    .fullScreenCover(isPresented: $expanded, onDismiss: {
      paperBackground()
      coverage = model.style == .coverage
      if !coverage, model.styles.contains(.photo) { model.setStyle(.photo) }
    }) { PreviewScreen(model: model) }
  }
  private func paperBackground() {
    model.scene.scene.background.contents = Fieldwork.uiPaper
    model.scene.view.backgroundColor = Fieldwork.uiPaper
  }
}

import ARKit
import RoomPlan
import SwiftUI

/// Full-screen capture: one pass per room. Camera + coverage mesh + RoomPlan's live walls.
struct CaptureScreen: View {
  @ObservedObject var controller: CaptureController
  let onClose: () -> Void
  @State private var reviewing = false
  @State private var confirmClose = false
  @State private var unmeasured: [ToMeasure] = []
  @ObservedObject private var pointMode = PointMode.shared
  @FocusState private var nameFocused: Bool
  /// top-right pill: tap for walls, photos, New scan, map switch
  @State private var showDetails = false
  /// small live map in the corner (off by default to keep the camera view clear)
  @AppStorage("showGapMap") private var showLiveMap = true
  @State private var checkingSave = false
  @Environment(\.scenePhase) private var scenePhase
  static let roomSuggestions = ["Pump room", "Pump floor", "Valve chamber", "Wet well", "MCC room", "Chlorine room", "Generator room", "Store", "Outside yard", "Reservoir", "Inlet works", "Kiosk"]

  private var scanning: Bool { controller.phase == .scanning }

  var body: some View {
    ZStack {
      ARViewContainer(view: controller.scanView.view).ignoresSafeArea()
      FieldToolsOverlay(controller: controller)

      VStack {
        topBar
        if let notice = controller.notice {
          Label(notice, systemImage: "checkmark.circle.fill")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(10)
            .background(.green.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal)
            .transition(.opacity)
        }
        Spacer()
        if scanning, let issue = controller.trackingIssue {
          HStack(spacing: 10) {
            if let url = controller.recoveryPhoto, let image = UIImage(contentsOfFile: url.path) {
              Image(uiImage: image).resizable().scaledToFill().frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
              Image(systemName: "viewfinder.trianglebadge.exclamationmark").font(.title3)
            }
            Text(Self.shortIssue(issue, photo: controller.recoveryPhoto != nil))
              .font(.footnote.weight(.semibold))
              .lineLimit(2)
              .frame(maxWidth: .infinity, alignment: .leading)
            Button("Save", action: controller.finishRoom)
              .font(.footnote.weight(.semibold))
              .buttonStyle(.bordered)
              .controlSize(.small)
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .frame(maxWidth: 500)
          .background(.regularMaterial, in: Capsule())
          .padding(.horizontal)
          .accessibilityElement(children: .combine)
          .accessibilityLabel("Paused: \(issue.message)")
        }
        if scanning, let coach = controller.coaching {
          Label(coach, systemImage: coach.hasPrefix("Slow") ? "tortoise.fill" : "arrow.down.forward.and.arrow.up.backward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(10)
            .background(Color(red: 0.196, green: 0.341, blue: 0.549).opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal)
            .transition(.opacity)
        }
        if let warning = controller.lastWarning {
          Text(warning)
            .font(.footnote)
            .padding(10)
            .background(.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal)
        }
        bottomPanel
      }
      .padding(.bottom, 8)
      .animation(.easeInOut(duration: 0.3), value: controller.notice)
    }
    .confirmationDialog("Not measured yet", isPresented: Binding(get: { !unmeasured.isEmpty }, set: { if !$0 { unmeasured = [] } }), titleVisibility: .visible) {
      Button("Measure them now", role: .cancel) { unmeasured = [] }
      Button("Save area anyway") { unmeasured = []; controller.finishRoom() }
    } message: {
      Text(unmeasured.map(\.label).joined(separator: ", ") + " from the walk-around video. Tap Opening and the two opposite corners, or type the tape size later in the Site register.")
    }
    .confirmationDialog("Leave this session?", isPresented: $confirmClose, titleVisibility: .visible) {
      if !controller.rooms.isEmpty && controller.phase == .betweenRooms {
        Button("Save \(controller.rooms.count) area\(controller.rooms.count == 1 ? "" : "s") and finish") {
          Task { await controller.finishSession() }
        }
      }
      Button(controller.rooms.isEmpty ? "Discard session" : "Discard session and its \(controller.rooms.count) area\(controller.rooms.count == 1 ? "" : "s")", role: .destructive) {
        controller.abandon()
        onClose()
      }
      Button("Keep scanning", role: .cancel) {}
    }
    .sheet(isPresented: $reviewing) {
      if let source = controller.reviewSource {
        NavigationStack { ScanReview(source: source).toolbar { Button("Done") { reviewing = false } } }
      }
    }
    .onChange(of: controller.phase) { old, next in
      if old == .finishingRoom, next == .betweenRooms, controller.reviewSource != nil, !controller.captureBudget.constrained { reviewing = true }
    }
    .onAppear { controller.begin() }
    .onChange(of: scenePhase) { _, phase in
      // leaving the app interrupts the camera: don't keep counting coverage across the gap
      if phase != .active { controller.pause() }
    }
    .statusBarHidden()
  }

  // MARK: top

  private var topBar: some View {
    HStack(alignment: .top) {
      Button {
        if controller.phase == .done { onClose() } else { confirmClose = true }
      } label: {
        Image(systemName: "xmark")
          .font(.headline)
          .frame(width: 44, height: 44)
          .background(.ultraThinMaterial, in: Circle())
      }
      Spacer()
      VStack(alignment: .trailing, spacing: 6) {
        if scanning {
          scanBar
        } else {
        Button { withAnimation(.easeInOut(duration: 0.2)) { showDetails.toggle() } } label: {
          HStack(spacing: 6) {
            Text(scanning ? "\(controller.roomName) · \(controller.stats.percent)%" : "\(controller.rooms.count) area\(controller.rooms.count == 1 ? "" : "s") · \(controller.photoCount) photos")
              .font(.subheadline.weight(.semibold).monospacedDigit())
              .lineLimit(1)
            if scanning {
              TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Label(Self.clock(controller.scanSeconds(at: ctx.date)), systemImage: "timer")
                  .font(.caption.weight(.bold).monospacedDigit())
              }
              .accessibilityLabel("Scanning time")
            }
            if scanning {
              // memory used: iOS closes the app near 100 %; amber from 75 %, red from 85 %, room saves itself at 90 %
              Label("\(controller.memoryPercent)%", systemImage: "memorychip")
                .font(.caption.weight(.bold).monospacedDigit())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(controller.memoryPercent >= 85 ? Color.red : (controller.memoryPercent >= 75 ? Color.orange : Color.white.opacity(0.2)), in: Capsule())
                .accessibilityLabel("Memory \(controller.memoryPercent) percent used")
              if controller.thermalLevel >= 2 {
                Image(systemName: "thermometer.sun.fill").font(.caption.weight(.bold))
                  .padding(.horizontal, 6).padding(.vertical, 2)
                  .background(controller.thermalLevel >= 3 ? Color.red : Color.orange, in: Capsule())
                  .accessibilityLabel("Phone is hot")
              }
            }
            Image(systemName: showDetails ? "chevron.up" : "chevron.down").font(.caption2.weight(.bold))
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .frame(height: 36)
          .background(.black.opacity(0.45), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showDetails ? "Hide scan details" : "Show scan details")
        }
        if showDetails {
        HStack(spacing: 10) {
          if scanning {
            VStack(spacing: 3) {
              CoverageRing(percent: controller.stats.percent).frame(width: 44, height: 44)
              Text("Photo detail").font(.system(size: 9, weight: .semibold))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Photo detail, \(controller.stats.percent) percent of observed surfaces")
          }
          VStack(alignment: .trailing, spacing: 2) {
            if scanning {
              Text(controller.roomName).font(.headline)
              Text(controller.meshReady ? "\(controller.coverage.walls.count) walls measured" : "Starting LiDAR…")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            }
            Text("\(controller.rooms.count) area\(controller.rooms.count == 1 ? "" : "s") · \(controller.photoCount) photos")
              .font(.caption.monospacedDigit())
            if controller.phase != .relocalizing {
              HStack(spacing: 6) {
                AlignmentBadge(alignment: controller.alignment)
                MapStatusDot(status: controller.mappingStatus)
              }
            }
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        if scanning {
          Toggle(isOn: $showLiveMap) { Label("Map", systemImage: "map").font(.caption.weight(.semibold)) }
            .toggleStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        }
        if controller.hasGhost, controller.alignment.method == "relocalized", controller.phase == .betweenRooms || scanning {
          Toggle(isOn: $controller.ghostVisible) {
            Label("Earlier scan", systemImage: controller.ghostVisible ? "eye" : "eye.slash")
              .font(.caption.weight(.semibold))
          }
          .toggleStyle(.button)
          .buttonStyle(.bordered)
          .controlSize(.small)
          .tint(.green)
        }
        if scanning && showLiveMap {
          liveMap
        }
      }
    }
    .padding(.horizontal)
    .padding(.top, 8)
  }

  /// one dark bar while scanning: area, timer, photographed, memory, phone heat (tap for more detail)
  private var scanBar: some View {
    Button { withAnimation(.easeInOut(duration: 0.2)) { showDetails.toggle() } } label: {
      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .top, spacing: 8) {
          VStack(alignment: .leading, spacing: 1) {
            Text("SCANNING").font(.caption2.weight(.semibold)).tracking(1.2).foregroundStyle(Fieldwork.headerText)
            Text(controller.roomName).font(.headline).lineLimit(1)
          }
          Spacer(minLength: 4)
          TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(Self.clock(controller.scanSeconds(at: ctx.date))).font(.title3.weight(.bold).monospacedDigit())
          }
          .accessibilityLabel("Scanning time")
          Image(systemName: showDetails ? "chevron.up" : "chevron.down").font(.caption.weight(.bold)).padding(.top, 6)
        }
        HStack(spacing: 6) {
          scanTile("Photographed", "\(controller.stats.percent)%", controller.stats.percent >= 80 ? Fieldwork.mint : .white)
          // memory used: iOS closes the app near 100 %; amber from 75 %, red from 85 %, the area saves itself at 90 %
          scanTile("Memory", "\(controller.memoryPercent)%",
                   controller.memoryPercent >= 85 ? Color(red: 1, green: 0.45, blue: 0.45) : (controller.memoryPercent >= 75 ? .orange : .white))
          scanTile("Phone heat", controller.thermalLevel >= 3 ? "Hot" : (controller.thermalLevel >= 2 ? "Warm" : "OK"),
                   controller.thermalLevel >= 3 ? Color(red: 1, green: 0.45, blue: 0.45) : (controller.thermalLevel >= 2 ? .orange : .white))
        }
      }
      .foregroundStyle(.white)
      .padding(10)
      .frame(maxWidth: 420)
      .background(Fieldwork.glass, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityHint(showDetails ? "Hides scan details" : "Shows scan details")
  }

  private func scanTile(_ label: String, _ value: String, _ color: Color) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(label).font(.caption2).foregroundStyle(.white.opacity(0.75)).lineLimit(1).minimumScaleFactor(0.8)
      Text(value).font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(color)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 8).padding(.vertical, 5)
    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
  }

  private func controlTile(_ icon: String, _ text: String) -> some View {
    VStack(spacing: 2) {
      Image(systemName: icon).font(.system(size: 17, weight: .semibold))
      Text(text).font(.system(size: 10, weight: .bold))
    }
    .foregroundStyle(.white)
    .frame(width: 52, height: 52)
    .background(Fieldwork.glass, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
  }

  /// Heading-up map: walls go green once a sharp photo sees them roughly head-on
  private var liveMap: some View {
    VStack(spacing: 4) {
      CoverageMap(coverage: controller.coverage, camera: controller.cameraPose, photos: controller.photoPositions,
                  redSpots: controller.stats.redSpots, cells: controller.stats.cells)
        .frame(width: 140, height: 140)
      Text("Gaps").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.8))
    }
    .padding(8)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
  }

  // MARK: bottom

  @ViewBuilder
  private var bottomPanel: some View {
    switch controller.phase {
    case .relocalizing:
      RelocalizationPanel(controller: controller)
    case .betweenRooms:
      if controller.sessionNeedsRestart {
        panel {
          Label("Scan ended", systemImage: "exclamationmark.triangle.fill").font(.headline)
          Text("The phone lost its position. The available area data has been saved. Finish this session, then start a new capture from the site screen.")
            .font(.subheadline)
          roomList
          Button("Finish and keep saved areas") { Task { await controller.finishSession() } }
            .buttonStyle(.borderedProminent)
        }
      } else { betweenRooms }
    case .scanning:
      if controller.paused { pausedPanel } else { scanControls }
    case .finishingRoom:
      status("Saving \(controller.roomName)…")
    case .finishing:
      status(controller.finishingStep.isEmpty ? "Saving…" : controller.finishingStep)
    case .done:
      done
    case .failed(let message):
      panel {
        Text("Couldn't save the scan").font(.headline)
        Text(message).font(.footnote)
        Text("Keep this screen open while freeing storage, then retry. Files already written are kept.").font(.caption)
        Button("Retry saving") { Task { await controller.finishSession() } }.buttonStyle(.borderedProminent)
        Button("Close", action: onClose).buttonStyle(.bordered)
      }
    }
  }

  private var betweenRooms: some View {
    panel {
      if controller.rooms.isEmpty {
        if controller.alignment.method == "relocalized" {
          Text("You're lined up with \(controller.zoneName). The faint green is what you scanned before\(controller.priorPhotoCount > 0 ? "; surfaces its \(controller.priorPhotoCount) photos already cover start out green" : ""). Scan a new area, or rescan one to replace it.")
            .font(.subheadline)
        } else {
          Text("Walk slowly round the area. Red needs more photos, green is done.")
            .font(.subheadline)
        }
      } else {
        CoverageMap(coverage: controller.coverage, camera: nil, photos: controller.photoPositions)
          .frame(height: 150)
          .frame(maxWidth: .infinity)
        if let last = controller.rooms.last {
          Text("\(last.name): \(last.photographedPercent.map { "\($0)% photo detail" } ?? "not measured") · \(last.detailPhotos ?? 0) photos\(last.mesh == nil ? " · no mesh" : "")")
            .font(.footnote)
        }
        Button("Review saved area in 3D") { reviewing = true }.buttonStyle(.borderedProminent)
        Text("Inspect the textured scan before leaving. Use coverage colours in the preview to check gaps.").font(.caption)
        roomList
        Text("Walk into the next area, then start it. Stay in this session so the areas line up.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      if controller.requiresFreshScan {
        Text("This scan is saved. Finish this session, then tap Scan an area to continue with a fresh capture.").font(.headline)
      }
      TextField("Area name, e.g. Pump room, Valve chamber", text: $controller.roomName)
        .textFieldStyle(.roundedBorder)
        .submitLabel(.go)
        .focused($nameFocused)
        .onSubmit(controller.startRoom)
      // only rooms already scanned on this site (tap one to rescan it); no house room suggestions
      if !controller.existingRooms.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          // rooms scanned before in this area first: picking one rescans (replaces) it
          ForEach(controller.existingRooms) { existing in
            let name = existing.name
            Button {
              controller.selectRoom(existing)
            } label: {
              Label(name, systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(controller.roomName == name ? .accentColor : .green)
          }
        }
      }
      }
      if controller.selectedRoomID != nil {
        Text("Rescan: this becomes \(controller.roomName)'s active scan (the old one stays in its history).")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      Toggle(isOn: $controller.outdoorMode) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Outdoor / equipment").font(.subheadline.weight(.semibold))
          Text("No walls, just shape and photos").font(.caption).foregroundStyle(.secondary)
        }
      }
      Toggle("HD photos", isOn: $controller.highResolutionPhotos)
        .font(.subheadline.weight(.semibold))
      Button {
        controller.startRoom()
      } label: {
        Label(controller.canStartRoom ? "Start scan" : "Name the area to start", systemImage: "viewfinder")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .disabled(!controller.canStartRoom)
      if !controller.rooms.isEmpty {
        HStack {
          Button("Redo last area", role: .destructive, action: controller.discardLastRoom)
          Spacer()
          Button("Finish session") { Task { await controller.finishSession() } }
            .buttonStyle(.bordered)
        }
      }
    }
  }

  private func scannedHere(_ name: String) -> Bool {
    controller.rooms.contains { HouseProject.roomKey($0.name) == HouseProject.roomKey(name) }
  }

  private var pausedPanel: some View {
    panel {
      Label("Paused", systemImage: "pause.circle.fill").font(.headline)
      Text("No photos, depth or coverage while paused. Tracking keeps running: keep the camera pointed at the area (not the floor or your pocket) so it doesn't lose its place.")
        .font(.footnote)
        .foregroundStyle(.secondary)
      Button {
        controller.resume()
      } label: {
        Label("Resume \(controller.roomName)", systemImage: "play.fill").frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      Button("Finish area and save what is available", action: controller.finishRoom)
        .buttonStyle(.bordered)
    }
  }

  private var roomList: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(controller.rooms) { room in
        HStack {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          Text(room.name)
          Spacer()
          if let pc = room.photographedPercent {
            Text("\(pc)% photo detail").font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(pc >= 85 ? .green : .orange)
          }
          Text("\(room.walls)w \(room.doors + room.openings)d \(room.windows)win \(room.objects)obj")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private var scanControls: some View {
    VStack(spacing: 10) {
      if controller.captureReady {
        if controller.coveragePlateau && !controller.quality.ready {
          tip("Not improving much: you can save now.")
        } else if controller.quality.ready {
          tip(controller.quality.message)
        }
        if controller.captureBudget.constrained { Text("Reducing background capture to keep scanning responsive.").font(.caption).foregroundStyle(.white) }
      }
      HStack(spacing: 10) {
        Spacer().frame(width: 52) // hold-to-talk mic sits here (FieldToolsOverlay)
        Button(action: controller.pause) { controlTile("pause.fill", "Pause") }
          .buttonStyle(.plain)
          .accessibilityLabel("Pause")
        shutter
        Button { controller.nextSection() } label: { controlTile("square.split.2x1", "Next") }
          .buttonStyle(.plain)
          .accessibilityLabel("Save this section and carry on scanning the next")
        Button { checkingSave = true } label: {
          Text(controller.quality.ready ? "Finish" : "Save")
            .font(.headline).foregroundStyle(.white)
            .frame(minWidth: 64, minHeight: 52).padding(.horizontal, 6)
            .background(controller.quality.ready ? Fieldwork.green : Fieldwork.navy, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal)
    .sheet(isPresented: $checkingSave) { saveCheck }
  }

  static func clock(_ t: TimeInterval) -> String {
    let s = Int(t)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
  }

  private func saveArea() {
    let left = OpeningChecklist.remaining(house: controller.house, current: controller.bundle)
    if left.isEmpty { controller.finishRoom() } else { unmeasured = left }
  }

  /// "Check before you save": photo score and a north-up gap map of this area
  private var saveCheck: some View {
    let cells = controller.stats.cells
    let gaps = Float(cells.filter { $0.z < 0.35 }.count) * CoverageEngine.cellSize * CoverageEngine.cellSize
    let far = Float(cells.filter { $0.z >= 0.35 && $0.z < CoverageEngine.goodScore }.count) * CoverageEngine.cellSize * CoverageEngine.cellSize
    return NavigationStack {
      let pct = controller.stats.percent
      let good = pct >= 85
      ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        VStack(alignment: .leading, spacing: 8) {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(pct)%").font(.system(size: 44, weight: .bold).monospacedDigit()).foregroundStyle(good ? Fieldwork.green : Fieldwork.amber)
            Text("photographed well").font(.headline).foregroundStyle(Fieldwork.secondary)
            Spacer()
            ClarityTag(text: good ? "Good to save" : "Gaps left", color: good ? Fieldwork.green : Fieldwork.amber)
          }
          ClarityProgressBar(fraction: Double(pct) / 100, tint: good ? Fieldwork.green : Fieldwork.amber)
        }
        .padding(14).clarityCard()
        HStack(spacing: 10) {
          ClarityStat(value: Self.clock(controller.scanSeconds(at: Date())), label: "scanned for")
          ClarityStat(value: String(format: "%.1f m²", gaps), label: "no photo")
          ClarityStat(value: String(format: "%.1f m²", far), label: "only from far")
        }
        CoverageMap(coverage: controller.coverage, camera: nil, photos: controller.photoPositions,
                    redSpots: [], cells: cells)
          .frame(height: 300).frame(maxWidth: .infinity)
          .background(Fieldwork.navy, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        HStack(spacing: 14) {
          Label("no photo", systemImage: "square.fill").foregroundStyle(CoverageMap.cellColor(0))
          Label("only from far", systemImage: "square.fill").foregroundStyle(Fieldwork.amber)
          Label("done", systemImage: "square.fill").foregroundStyle(Fieldwork.green)
        }.font(.footnote.weight(.semibold))
        Text("Seen from above, north up. Walk to the pink and amber squares and point the camera at them from 1–2 m, then save.")
          .font(.footnote).foregroundStyle(Fieldwork.secondary)
        HStack(spacing: 10) {
          Button { checkingSave = false } label: { ClarityTileLabel(title: "Fill the gaps", systemImage: "arrow.uturn.backward") }
            .buttonStyle(ClarityTileButtonStyle(filled: !good))
          Button { checkingSave = false; saveArea() } label: { ClarityTileLabel(title: "Save area", systemImage: "checkmark.circle.fill") }
            .buttonStyle(ClarityTileButtonStyle(filled: good))
        }
      }
      .padding()
      }
      .background(Fieldwork.paper)
      .tint(Fieldwork.blue)
      .navigationTitle("Check before you save")
      .navigationBarTitleDisplayMode(.inline)
    }
    .presentationDetents([.large])
  }

  private var shutter: some View {
    Button {
      if pointMode.armed != nil { pointMode.onShutter?() } else { controller.takePhoto() }
    } label: {
      if pointMode.armed != nil {
        VStack(spacing: 0) {
          Image(systemName: "scope").font(.title2)
          Text(pointMode.shutterLabel).font(.system(size: 9, weight: .bold))
        }
        .frame(width: 60, height: 60)
        .background(Color.yellow, in: Circle())
        .foregroundStyle(.black)
      } else {
        Image(systemName: "camera.fill")
          .font(.title2)
          .frame(width: 60, height: 60)
          .background(.white, in: Circle())
          .foregroundStyle(.black)
      }
    }
    .disabled(pointMode.armed == nil && !controller.canTakePhoto)
    .opacity(pointMode.armed != nil || controller.canTakePhoto ? 1 : 0.4)
    .accessibilityLabel(pointMode.armed != nil ? "Set \(pointMode.shutterLabel)" : "Take reference photo")
  }

  private func tip(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .lineLimit(2)
      .multilineTextAlignment(.center)
      .padding(8)
      .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
  }

  private var done: some View {
    panel {
      Label("Saved", systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
      roomList
      HStack(spacing: 8) {
        AlignmentBadge(alignment: controller.alignment)
        Text(controller.mapSummary ?? "Map not saved").font(.caption).foregroundStyle(.secondary)
      }
      Text("Come back any time and tap **Scan an area**, or open a saved area and choose **Continue scanning**. Share from the site screen (send the .zip to the office).")
        .font(.footnote)
        .foregroundStyle(.secondary)
      Button("Close", action: onClose).buttonStyle(.borderedProminent)
    }
  }

  /// one line for the paused pill; the full sentence stays in Diagnostics for VoiceOver
  static func shortIssue(_ issue: TrackingRecovery.Issue, photo: Bool) -> String {
    switch issue {
    case .starting: "Finding position · aim at a doorway or equipment"
    case .motion: "Paused · slow down and hold steady"
    case .features: "Paused · aim at equipment or a doorway"
    case .relocalizing: photo ? "Paused · go back to this view, pan slowly" : "Paused · go back to a scanned area, pan slowly"
    case .unavailable: "Paused · hold steady"
    case .interrupted: "Paused · aim at a scanned area"
    case .stalled: "Paused · hold steady, or Save"
    case .settling: "Position found · hold steady"
    }
  }

  private func status(_ text: String) -> some View {
    panel {
      HStack(spacing: 12) {
        ProgressView()
        Text(text)
      }
    }
  }

  private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 12, content: content)
      .padding()
      .frame(maxWidth: 500)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
      .padding(.horizontal)
  }
}

/// Continue: find your place in the zone's saved map
private struct RelocalizationPanel: View {
  @ObservedObject var controller: CaptureController

  private var r: CaptureController.Relocalization { controller.reloc }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        Text(title).font(.headline)
        Spacer()
        if r.seconds > 0 { Text("\(r.seconds) s").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
      }
      Text(message).font(.subheadline)
      if r.stage == .checking {
        ProgressView(value: Double(r.progress))
          .tint(.green)
        if let c = r.check, c.known > 0 {
          Text("\(Int((c.wallKnown > 0 ? c.wallFraction : c.inlierFraction) * 100))% of the walls you see match\(c.median.map { String(format: " · off by %.0f mm", $0 * 1000) } ?? "")")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
          if c.needsCorner {
            Text("Now pan across a corner, a door frame or some equipment: one flat wall can't show whether it's slid sideways.")
              .font(.caption.weight(.semibold))
          } else if c.wallKnown < 100 {
            Text("Aim at walls and equipment you scanned before (not just the floor).")
              .font(.caption.weight(.semibold))
          }
        }
      }
      Text(r.tracking + " · " + r.reference).font(.caption).foregroundStyle(.secondary)
      if !controller.landmarks.isEmpty, r.stage == .searching || r.stage == .mismatch {
        Text("Spots you scanned before:").font(.caption.weight(.semibold))
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(controller.landmarks, id: \.self) { LandmarkThumb(url: $0) }
          }
        }
      }
      if r.seconds >= 20 || r.timedOut || r.stage == .mismatch {
        tips
      }
      if r.timedOut, r.stage != .mismatch {
        Text("Still can't find where you are.").font(.subheadline.weight(.semibold))
        HStack {
          Button("Keep trying", action: controller.keepTrying).buttonStyle(.bordered)
          Spacer()
          Button("Start a fresh scan", action: controller.startUnaligned).buttonStyle(.borderedProminent)
        }
      } else {
        HStack {
          if r.stage == .mismatch {
            Button("Try again", action: controller.retryRelocalization).buttonStyle(.borderedProminent)
          }
          Spacer()
          if r.seconds >= 20 || r.stage == .mismatch || isFailed {
            Button("Start a fresh scan", action: controller.startUnaligned).buttonStyle(.bordered)
          }
        }
      }
    }
    .padding()
    .frame(maxWidth: 500)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    .padding(.horizontal)
  }

  private var isFailed: Bool {
    if case .failed = r.stage { return true }
    return false
  }

  private var title: String {
    switch r.stage {
    case .loadingMap: "Loading \(controller.zoneName)…"
    case .searching: "Continue in \(controller.zoneName)"
    case .checking: "Found it: checking the fit"
    case .mismatch: "This doesn't line up"
    case .done: "Lined up"
    case .failed: "Can't continue from the saved map"
    }
  }

  private var message: String {
    switch r.stage {
    case .loadingMap: "Reading the saved map."
    case .searching: "Point at an area you already scanned and move slowly. When the phone recognizes it, your earlier scan appears in green."
    case .checking: "Hold on the area you scanned before. The green should sit right on the walls and equipment."
    case .mismatch: "The phone thinks it knows this place, but the green doesn't sit on the real surfaces. Try again from a spot with lots of detail, or start unaligned."
    case .done: ""
    case .failed(let m): m + " You can still scan: the session gets its own frame. Use Connect area afterward to align it with another area."
    }
  }

  private var tips: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text("• Turn on the same lights as last time.")
      Text("• Stand where you scanned before, like a doorway or a corner with equipment, 1–2 m back, and pan slowly.")
      Text("• Bare walls and floors don't work; aim at shelves, pictures, door frames.")
      Text("• Things moved since last time? Aim at something that didn't.")
    }
    .font(.caption)
    .foregroundStyle(.secondary)
  }
}

/// One earlier photo, loaded off main
private struct LandmarkThumb: View {
  let url: URL
  @State private var image: CGImage?
  var body: some View {
    Group {
      if let image {
        Image(decorative: image, scale: 1).resizable().scaledToFill()
      } else {
        Color.gray.opacity(0.3)
      }
    }
    .frame(width: 84, height: 112)
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .task {
      let u = url
      image = await Task.detached(priority: .utility) { PriorPhotos.thumbnail(u) }.value
    }
  }
}

/// "Relocalized ±2 cm" / "Unaligned" / "First in area"
struct AlignmentBadge: View {
  var alignment: HouseProject.Alignment
  var body: some View {
    let (text, color): (String, Color) = switch alignment.method {
    case "first": ("New scan", .blue)
    case "relocalized": (alignment.residualMeters.map { String(format: "Matched ±%.0f mm", $0 * 1000) } ?? "Matched", .green)
    case "unaligned": ("Not connected yet", .orange)
    case "manual", "icp": ("Connected", .teal)
    default: (alignment.method, .gray)
    }
    Text(text)
      .font(.caption2.weight(.semibold))
      .padding(.horizontal, 6).padding(.vertical, 2)
      .background(color.opacity(0.25), in: Capsule())
      .foregroundStyle(color)
  }
}

/// ARKit's world-mapping status: green once the map is good enough to save
private struct MapStatusDot: View {
  var status: ARFrame.WorldMappingStatus
  var body: some View {
    let (text, color): (String, Color) = switch status {
    case .mapped: ("map", .green)
    case .extending: ("map", .yellow)
    case .limited: ("map", .orange)
    default: ("map", .gray)
    }
    HStack(spacing: 3) {
      Circle().fill(color).frame(width: 6, height: 6)
      Text(text).font(.caption2)
    }
  }
}

/// Percent photographed, as a ring
struct CoverageRing: View {
  var percent: Int
  var body: some View {
    ZStack {
      Circle().stroke(.white.opacity(0.25), lineWidth: 5)
      Circle()
        .trim(from: 0, to: CGFloat(min(100, percent)) / 100)
        .stroke(percent >= 85 ? Color.green : percent >= 50 ? .orange : .red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
        .rotationEffect(.degrees(-90))
        .animation(.easeOut(duration: 0.4), value: percent)
      Text("\(percent)%").font(.caption2.monospacedDigit().weight(.bold))
    }
  }
}

private struct Legend: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach([(Color.red, "needs photos"), (.green, "captured")], id: \.1) { color, label in
        HStack(spacing: 4) {
          Circle().fill(color).frame(width: 7, height: 7)
          Text(label).font(.system(size: 9))
        }
      }
    }
    .padding(6)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
  }
}

/// Hosts the scan's ARSCNView (camera + coverage mesh + RoomPlan outlines)
struct ARViewContainer: UIViewRepresentable {
  let view: ARSCNView
  func makeUIView(context: Context) -> ARSCNView { view }
  func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

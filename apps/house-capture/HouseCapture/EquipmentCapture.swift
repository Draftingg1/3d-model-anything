import ARKit
import QuickLook
import RealityKit
import SwiftUI
import UIKit

// Clarity Site: close-up 3D scan of one register item (pump, valve set) with Apple Object Capture.
// The LiDAR room scan can't resolve anything under ~2–3 cm (flanges, bolts, shafts all melt together);
// Object Capture builds the model from 60–120 photos instead, on the phone.
// Files: site/equipment/<item id>/images (the capture photos), /checkpoint, /model.usdz.

enum EquipmentModels {
  static func folder(site: URL, itemID: String) -> URL { site.appendingPathComponent("equipment/\(itemID)", isDirectory: true) }
  static func modelPath(_ itemID: String) -> String { "equipment/\(itemID)/model.usdz" }

  @MainActor static var supported: Bool { ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported }

  /// MB of capture photos kept for an item (they can be deleted once the model is built)
  static func photosMB(site: URL, itemID: String) -> Double {
    let dir = folder(site: site, itemID: itemID).appendingPathComponent("images")
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    let bytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    return Double(bytes) / 1_048_576
  }

  /// a model.usdz on disk that the register doesn't know about yet (e.g. a build that finished while the
  /// app was stuck or closed) is attached to its item
  @MainActor static func adoptBuiltModels(_ store: SiteStore) {
    var changed = false
    for (i, it) in store.site.items.enumerated() where it.model3D == nil && !EquipmentModelBuilder.shared.isBuilding(it.id) {
      let u = folder(site: store.folder, itemID: it.id).appendingPathComponent("model.usdz")
      if FileManager.default.fileExists(atPath: u.path) { store.site.items[i].model3D = modelPath(it.id); changed = true }
    }
    if changed { store.save() }
  }

  static func deletePhotos(site: URL, itemID: String) {
    let f = folder(site: site, itemID: itemID)
    try? FileManager.default.removeItem(at: f.appendingPathComponent("images"))
    try? FileManager.default.removeItem(at: f.appendingPathComponent("checkpoint"))
  }
}

/// Builds models on the phone in the background, so the user can leave the screen while it works.
@MainActor
final class EquipmentModelBuilder: ObservableObject {
  static let shared = EquipmentModelBuilder()
  /// item id → 0…1 while building
  @Published private(set) var progress: [String: Double] = [:]
  @Published private(set) var errors: [String: String] = [:]
  private var tasks: [String: Task<Void, Never>] = [:]

  func isBuilding(_ id: String) -> Bool { progress[id] != nil }

  func build(item id: String, store: SiteStore) {
    guard tasks[id] == nil else { return }
    let folder = EquipmentModels.folder(site: store.folder, itemID: id)
    let images = folder.appendingPathComponent("images", isDirectory: true)
    let output = folder.appendingPathComponent("model.usdz")
    errors[id] = nil
    progress[id] = 0
    tasks[id] = Task { [weak self] in
      do {
        var config = PhotogrammetrySession.Configuration()
        config.checkpointDirectory = folder.appendingPathComponent("checkpoint", isDirectory: true)
        let session = try PhotogrammetrySession(input: images, configuration: config)
        try? FileManager.default.removeItem(at: output)
        try session.process(requests: [.modelFile(url: output, detail: .reduced)])
        // the outputs stream stays open after the work is done: stop at processingComplete
        outputs: for try await out in session.outputs {
          switch out {
          case .requestProgress(_, let f):
            self?.progress[id] = f
          case .requestError(_, let e):
            self?.errors[id] = e.localizedDescription
          case .processingComplete, .processingCancelled:
            break outputs
          default:
            break
          }
        }
        if FileManager.default.fileExists(atPath: output.path) {
          if let i = store.site.items.firstIndex(where: { $0.id == id }) {
            store.site.items[i].model3D = EquipmentModels.modelPath(id)
            store.save()
          }
        } else if self?.errors[id] == nil {
          self?.errors[id] = "The phone couldn't build a model from these photos. Try again with more overlap, in shade."
        }
      } catch {
        self?.errors[id] = error.localizedDescription
      }
      self?.progress[id] = nil
      self?.tasks[id] = nil
    }
  }
}

/// Apple's guided capture: tap the item, walk round it (low, then high), the phone takes the photos.
struct EquipmentCaptureScreen: View {
  let folder: URL
  let title: String
  /// true when photos were captured and the model can be built
  let onDone: (Bool) -> Void
  @State private var session: ObjectCaptureSession?
  @State private var state = "starting"
  @State private var passDone = false
  @State private var passes = 1
  @State private var failure: String?

  var body: some View {
    ZStack {
      if let session {
        ObjectCaptureView(session: session).ignoresSafeArea()
      } else {
        Color.black.ignoresSafeArea()
      }
      VStack {
        HStack {
          Button { session?.cancel(); CaptureBreadcrumb.clear(); onDone(false) } label: { Image(systemName: "xmark").font(.title3.bold()).frame(width: 44, height: 44) }
            .foregroundStyle(.white).background(.black.opacity(0.45), in: Circle())
          Spacer()
          Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8).background(.black.opacity(0.45), in: Capsule())
        }.padding(.horizontal, 16).padding(.top, 8)
        Spacer()
        Text(hint).font(.footnote.weight(.semibold)).multilineTextAlignment(.center).lineLimit(3)
          .foregroundStyle(.white).padding(10).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 10)).padding(.horizontal, 24)
        HStack(spacing: 12) {
          if state == "ready" {
            Button("Continue") { _ = session?.startDetecting() }.buttonStyle(.borderedProminent).controlSize(.large)
          } else if state == "detecting" {
            Button("Start capture") { session?.startCapturing() }.buttonStyle(.borderedProminent).controlSize(.large)
          } else if state == "capturing" {
            Button("Finish") { session?.finish() }.buttonStyle(.bordered).controlSize(.large).tint(.white)
          }
        }.padding(.vertical, 20)
      }
      if state == "finishing" { ProgressView("Saving the photos…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) }
    }
    .task { await run() }
    .alert("Round \(passes) done", isPresented: $passDone) {
      Button("Go round again, higher") { passes += 1; session?.beginNewScanPass() }
      Button("Finish and build the model") { session?.finish() }
    } message: {
      Text("For a good model go round twice: once low (camera at the flanges) and once higher looking down. Then finish.")
    }
    .alert("Capture stopped", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil; onDone(false) } })) {
      Button("OK") { failure = nil; onDone(false) }
    } message: { Text(failure ?? "") }
    .statusBarHidden()
  }

  private var hint: String {
    switch state {
    case "ready": return "Point at the pump from about 1 m away, then tap Continue."
    case "detecting": return "Fit the box round the whole item (drag the corners), then Start capture."
    case "capturing": return "Walk slowly round it, keeping it in the middle. The ring fills as each side is photographed. Stay in shade if you can."
    default: return "Starting the camera…"
    }
  }

  private func run() async {
    let images = folder.appendingPathComponent("images", isDirectory: true)
    let checkpoint = folder.appendingPathComponent("checkpoint", isDirectory: true)
    try? FileManager.default.removeItem(at: images)
    try? FileManager.default.removeItem(at: checkpoint)
    try? FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
    CaptureBreadcrumb.set("creating the capture session")
    let s = ObjectCaptureSession()
    var config = ObjectCaptureSession.Configuration()
    config.checkpointDirectory = checkpoint
    CaptureBreadcrumb.set("starting the camera")
    s.start(imagesDirectory: images, configuration: config)
    CaptureBreadcrumb.set("showing the camera view")
    session = s
    Task { for await done in s.userCompletedScanPassUpdates where done { passDone = true } }
    for await st in s.stateUpdates {
      switch st {
      case .ready: state = "ready"; CaptureBreadcrumb.set("ready (pointing at the item)")
      case .detecting: state = "detecting"; CaptureBreadcrumb.set("fitting the box")
      case .capturing: state = "capturing"; CaptureBreadcrumb.set("capturing photos")
      case .finishing: state = "finishing"; CaptureBreadcrumb.set("saving the photos")
      case .completed:
        state = "completed"
        CaptureBreadcrumb.clear()
        onDone(true)
        return
      case .failed(let e):
        failure = e.localizedDescription
        return
      default: break
      }
    }
  }
}

/// AR Quick Look of a built model (rotate, zoom, or place it in the room in AR).
/// Shown on its own, full screen, from the top view controller – the way Apple expects. Build 24 put the
/// Quick Look controller inside a SwiftUI sheet, which closed the app on P-02 (7 Dec 2026).
final class ModelPreviewSource: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
  /// kept alive while the viewer is open (the controller only holds it weakly)
  static var current: ModelPreviewSource?
  let url: URL
  init(url: URL) { self.url = url }
  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    let item = ARQuickLookPreviewItem(fileAt: url)
    item.allowsContentScaling = true
    return item
  }
  func previewControllerDidDismiss(_ controller: QLPreviewController) {
    CaptureBreadcrumb.clear()
    ModelPreviewSource.current = nil
  }
}

enum ModelPreview {
  enum Check { case ok, missing, stillBuilding, damaged }

  /// a .usdz is a zip: it must start with a zip header and end with the zip's closing record.
  /// A file that was only half written when the build stopped fails this.
  static func check(_ url: URL, building: Bool) -> Check {
    if building { return .stillBuilding }
    guard let h = try? FileHandle(forReadingFrom: url) else { return .missing }
    defer { try? h.close() }
    guard let size = try? h.seekToEnd(), size > 1024 else { return .damaged }
    guard (try? h.seek(toOffset: 0)) != nil, let head = try? h.read(upToCount: 4), head == Data([0x50, 0x4B, 0x03, 0x04]) else { return .damaged }
    let tailLen = min(size, UInt64(70_000))
    guard (try? h.seek(toOffset: size - tailLen)) != nil, let tail = try? h.read(upToCount: Int(tailLen)) else { return .damaged }
    return tail.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards) != nil ? .ok : .damaged
  }

  @MainActor static func present(_ url: URL) {
    guard let top = topViewController() else { return }
    let s = ModelPreviewSource(url: url)
    ModelPreviewSource.current = s
    let c = QLPreviewController()
    c.dataSource = s
    c.delegate = s
    c.modalPresentationStyle = .fullScreen
    CaptureBreadcrumb.set("Opening 3D model")
    top.present(c, animated: true)
  }

  @MainActor private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
    while let p = vc?.presentedViewController, !p.isBeingDismissed { vc = p }
    return vc
  }
}

/// the "3D model" section of the item editor
struct EquipmentModelSection: View {
  @ObservedObject var store: SiteStore
  @Binding var item: EquipmentItem
  @ObservedObject private var builder = EquipmentModelBuilder.shared
  @State private var capturing = false
  @State private var confirmDelete = false
  @State private var openProblem: String?
  @State private var damaged = false
  /// the last attempt to open this item's model never came back (the app closed)
  @State private var lastOpenFailed = CaptureBreadcrumb.last?.hasPrefix("Opening 3D model") == true

  private var current: EquipmentItem { store.site.items.first { $0.id == item.id } ?? item }
  private var modelURL: URL? {
    guard let p = current.model3D, SiteIO.isSafe(p) else { return nil }
    let u = store.folder.appendingPathComponent(p)
    return FileManager.default.fileExists(atPath: u.path) ? u : nil
  }

  var body: some View {
    Section {
      if let f = builder.progress[item.id] {
        HStack {
          ProgressView(value: f).frame(maxWidth: .infinity)
          Text("\(Int(f * 100))%").font(.caption.monospacedDigit())
        }
        Text("Building the 3D model on the phone. You can leave this screen; it carries on.").font(.caption).foregroundStyle(.secondary)
      } else if modelURL != nil {
        Button { openModel() } label: { Label("View 3D model", systemImage: "cube.fill").font(.headline) }
        if let p = openProblem { Text(p).font(.caption).foregroundStyle(.orange) }
        if damaged && EquipmentModels.photosMB(site: store.folder, itemID: item.id) > 1 {
          Button { damaged = false; openProblem = nil; builder.build(item: item.id, store: store) } label: {
            Label("Build the model again from the capture photos", systemImage: "hammer")
          }
        }
        if lastOpenFailed {
          Text("Last time the 3D model was opened, the app closed. Try again; if it closes again, use Share model file and send it to the office.")
            .font(.caption).foregroundStyle(.orange)
        }
        if let u = modelURL {
          ShareLink(item: u) { Label("Share model file (.usdz)", systemImage: "square.and.arrow.up") }
        }
        Button { capturing = true } label: { Label("Scan again", systemImage: "arrow.clockwise") }
        let mb = EquipmentModels.photosMB(site: store.folder, itemID: item.id)
        if mb > 1 {
          Button(role: .destructive) { confirmDelete = true } label: { Label(String(format: "Delete capture photos (%.0f MB), keep the model", mb), systemImage: "trash") }
        }
      } else {
        Button { capturing = true } label: { Label("Scan object in detail", systemImage: "cube.transparent").font(.headline) }
          .disabled(!EquipmentModels.supported)
        if EquipmentModels.photosMB(site: store.folder, itemID: item.id) > 1 {
          Button { builder.build(item: item.id, store: store) } label: { Label("Build the model from the last capture", systemImage: "hammer") }
        }
      }
      if let e = builder.errors[item.id] { Text(e).font(.caption).foregroundStyle(.red) }
    } header: { Text("Scan object (3D model)") } footer: {
      Text(EquipmentModels.supported
           ? "Close-up photo scan of just this item: flanges, bolts and nameplate show properly. About 3–5 min walking round it twice, then 2–5 min for the phone to build it."
           : "This phone can't do Object Capture (needs an iPhone with LiDAR).")
    }
    .onAppear { EquipmentModels.adoptBuiltModels(store) }
    .fullScreenCover(isPresented: $capturing) {
      EquipmentCaptureScreen(folder: EquipmentModels.folder(site: store.folder, itemID: item.id), title: item.tag) { ok in
        capturing = false
        if ok {
          if !store.site.items.contains(where: { $0.id == item.id }) { store.upsert(item) } // new item: save it first
          builder.build(item: item.id, store: store)
        }
      }
    }
    .confirmationDialog("Delete the capture photos?", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("Delete photos, keep the model", role: .destructive) { EquipmentModels.deletePhotos(site: store.folder, itemID: item.id) }
    } message: { Text("The 3D model stays. Without the photos it can't be rebuilt later at higher quality in the office.") }
  }

  private func openModel() {
    openProblem = nil
    damaged = false
    lastOpenFailed = false
    guard let url = modelURL else { openProblem = "The model file isn't on the phone any more. Scan again."; return }
    switch ModelPreview.check(url, building: builder.isBuilding(item.id)) {
    case .ok: ModelPreview.present(url)
    case .missing: openProblem = "The model file isn't on the phone any more. Scan again."
    case .stillBuilding: openProblem = "The model is still being built. Wait for it to finish."
    case .damaged:
      damaged = true
      openProblem = "The model file is damaged (the build didn't finish writing it). Build it again from the capture photos, or Scan again."
    }
  }
}

// MARK: - Scan object (from the site screen): pick or create the register item, then capture

/// where the last capture got to, so a crash can be traced next time ("objectCaptureStep")
enum CaptureBreadcrumb {
  static let key = "objectCaptureStep"
  static func set(_ step: String) { UserDefaults.standard.set(step + " · " + Date().formatted(date: .omitted, time: .standard), forKey: key) }
  static func clear() { UserDefaults.standard.removeObject(forKey: key) }
  static var last: String? { UserDefaults.standard.string(forKey: key) }
}

struct ScanObjectScreen: View {
  let house: HouseProject
  @StateObject private var store: SiteStore
  @ObservedObject private var builder = EquipmentModelBuilder.shared
  @Environment(\.dismiss) private var dismiss
  @State private var target: EquipmentItem?
  @State private var lastCrash: String?

  init(house: HouseProject) {
    self.house = house
    _store = StateObject(wrappedValue: SiteStore.shared(houseURL: house.url, fallbackName: house.name))
  }

  var body: some View {
    NavigationStack {
      List {
        if let c = lastCrash {
          Section {
            Label("Last object scan stopped at: \(c)", systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
          }
        }
        if !EquipmentModels.supported {
          Section { Text("This phone can't do Object Capture (needs an iPhone with LiDAR).").foregroundStyle(.red) }
        }
        Section("Existing item") {
          if store.site.items.isEmpty { Text("Nothing in the register yet: start a new item below.").font(.footnote).foregroundStyle(.secondary) }
          ForEach(store.site.items.sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }) { item in
            Button { target = item } label: {
              HStack {
                Image(systemName: item.kind.symbol).frame(width: 26).foregroundStyle(.blue)
                Text(item.tag).bold()
                Text(item.summary).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if let f = builder.progress[item.id] { Text("building \(Int(f * 100))%").font(.caption).foregroundStyle(.orange) }
                else if item.model3D != nil { Image(systemName: "cube.fill").foregroundStyle(.green) }
              }
            }.buttonStyle(.plain).disabled(!EquipmentModels.supported)
          }
        }
        Section("New item") {
          ForEach(EquipmentKind.allCases) { k in
            Button {
              var item = EquipmentItem(id: SiteIO.newID(), tag: store.nextTag(k), kind: k)
              item.location = "Scanned in detail"
              store.upsert(item)
              target = item
            } label: { Label(k.title, systemImage: k.symbol) }.disabled(!EquipmentModels.supported)
          }
        }
      }
      .navigationTitle("Scan object")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
      .onAppear { lastCrash = CaptureBreadcrumb.last; CaptureBreadcrumb.clear(); EquipmentModels.adoptBuiltModels(store) }
      .fullScreenCover(item: $target) { item in
        EquipmentCaptureScreen(folder: EquipmentModels.folder(site: store.folder, itemID: item.id), title: item.tag) { ok in
          target = nil
          if ok { builder.build(item: item.id, store: store) }
        }
      }
    }
  }
}

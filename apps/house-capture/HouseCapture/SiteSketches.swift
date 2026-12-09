import PDFKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import VisionKit

// Site sketches: the paper drawings made on site, scanned with Apple's document camera
// (auto-crop, flattened). One PDF per sketch in <site>/sketches/, plus a small JPEG thumbnail.
// Send to office copies them to the job's 07 SITE\05 SKETCHES. (Brendan, 7 Dec 2026)

struct SiteSketch: Codable, Identifiable, Equatable {
  var id: String
  var title: String
  /// sketches/<id>.pdf
  var file: String
  /// sketches/<id>.jpg (first page, small)
  var thumb: String?
  var pages: Int
  var createdAt: Date = Date()
  /// the area (room id) it was added from, if any
  var area: String? = nil
  /// "scan", "photo" or "file"
  var source: String? = nil
}

enum SketchStore {
  /// one PDF per scan, each page sized to its image (fits on A4 / A3 when printed at 100 %)
  static func save(_ images: [UIImage], title: String, siteFolder: URL) throws -> SiteSketch {
    let id = SiteIO.newID()
    let dir = siteFolder.appendingPathComponent("sketches", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let pdfURL = dir.appendingPathComponent("\(id).pdf")
    let meta = [kCGPDFContextTitle as String: title, kCGPDFContextCreator as String: "Clarity Site"]
    let fmt = UIGraphicsPDFRendererFormat()
    fmt.documentInfo = meta
    let first = images.first.map { pageRect($0) } ?? CGRect(x: 0, y: 0, width: 595, height: 842)
    let r = UIGraphicsPDFRenderer(bounds: first, format: fmt)
    try r.writePDF(to: pdfURL) { ctx in
      for img in images {
        let rect = pageRect(img)
        ctx.beginPage(withBounds: rect, pageInfo: [:])
        img.draw(in: rect)
      }
    }
    var thumb: String?
    if let img = images.first, let data = img.resized(maxEdge: 600).jpegData(compressionQuality: 0.75) {
      let t = dir.appendingPathComponent("\(id).jpg")
      try? data.write(to: t, options: .atomic)
      thumb = "sketches/\(id).jpg"
    }
    return SiteSketch(id: id, title: title, file: "sketches/\(id).pdf", thumb: thumb, pages: images.count)
  }

  /// a PDF picked from Files: copied in as it is, thumbnail from page 1
  static func importPDF(_ src: URL, title: String, siteFolder: URL) throws -> SiteSketch {
    let id = SiteIO.newID()
    let dir = siteFolder.appendingPathComponent("sketches", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dest = dir.appendingPathComponent("\(id).pdf")
    let scoped = src.startAccessingSecurityScopedResource()
    defer { if scoped { src.stopAccessingSecurityScopedResource() } }
    try FileManager.default.copyItem(at: src, to: dest)
    guard let doc = PDFDocument(url: dest), doc.pageCount > 0 else {
      try? FileManager.default.removeItem(at: dest)
      throw SiteError("That PDF couldn't be opened.")
    }
    var thumb: String?
    if let page = doc.page(at: 0), let data = page.thumbnail(of: CGSize(width: 600, height: 600), for: .mediaBox).jpegData(compressionQuality: 0.75) {
      try? data.write(to: dir.appendingPathComponent("\(id).jpg"), options: .atomic)
      thumb = "sketches/\(id).jpg"
    }
    return SiteSketch(id: id, title: title, file: "sketches/\(id).pdf", thumb: thumb, pages: doc.pageCount, source: "file")
  }

  /// A4 short side 595 pt; long side follows the paper's own shape
  static func pageRect(_ img: UIImage) -> CGRect {
    let w = max(img.size.width, 1), h = max(img.size.height, 1)
    return w >= h ? CGRect(x: 0, y: 0, width: 842, height: 842 * h / w) : CGRect(x: 0, y: 0, width: 595, height: 595 * h / w)
  }

  static func delete(_ s: SiteSketch, siteFolder: URL) {
    for p in [s.file, s.thumb].compactMap({ $0 }) where SiteIO.isSafeSketch(p) {
      try? FileManager.default.removeItem(at: siteFolder.appendingPathComponent(p))
    }
  }

  /// "Sketch 3", the next free number
  static func nextTitle(_ list: [SiteSketch]) -> String {
    var n = list.count + 1
    while list.contains(where: { $0.title == "Sketch \(n)" }) { n += 1 }
    return "Sketch \(n)"
  }
}

extension SiteIO {
  static func isSafeSketch(_ path: String) -> Bool {
    path.hasPrefix("sketches/") && !path.contains("..")
  }
}

struct DocumentScanner: UIViewControllerRepresentable {
  var onDone: ([UIImage]) -> Void
  var onCancel: () -> Void

  func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
    let v = VNDocumentCameraViewController()
    v.delegate = context.coordinator
    return v
  }

  func updateUIViewController(_ vc: VNDocumentCameraViewController, context: Context) {}
  func makeCoordinator() -> Coordinator { Coordinator(self) }

  final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
    let parent: DocumentScanner
    init(_ p: DocumentScanner) { parent = p }
    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
      var images: [UIImage] = []
      for i in 0..<scan.pageCount { images.append(scan.imageOfPage(at: i)) }
      parent.onDone(images)
    }
    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { parent.onCancel() }
    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) { parent.onCancel() }
  }
}

struct SketchPDFView: UIViewRepresentable {
  let url: URL
  func makeUIView(context: Context) -> PDFView {
    let v = PDFView()
    v.autoScales = true
    v.backgroundColor = UIColor(Fieldwork.paper)
    v.document = PDFDocument(url: url)
    return v
  }
  func updateUIView(_ v: PDFView, context: Context) {}
}

/// Rows for the site register (Measure tab): scan a sketch, list, open, rename, delete
struct SketchesSection: View {
  @ObservedObject var store: SiteStore
  @State private var renaming: SiteSketch?
  @State private var newTitle = ""
  @State private var share: SiteShare?

  var body: some View {
    Section {
      SketchAdder(store: store)
        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
      ForEach((store.site.sketches ?? []).sorted { $0.createdAt > $1.createdAt }) { s in
        NavigationLink {
          SketchPDFView(url: store.folder.appendingPathComponent(s.file))
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(s.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
              ToolbarItem(placement: .primaryAction) {
                Button { share = SiteShare(url: store.folder.appendingPathComponent(s.file)) } label: { Image(systemName: "square.and.arrow.up") }
              }
            }
        } label: {
          HStack(spacing: 12) {
            if let t = s.thumb, SiteIO.isSafeSketch(t), let img = UIImage(contentsOfFile: store.folder.appendingPathComponent(t).path) {
              Image(uiImage: img).resizable().scaledToFill().frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
              RoundedRectangle(cornerRadius: 8).fill(Fieldwork.paper).frame(width: 52, height: 52)
                .overlay(Image(systemName: "doc").foregroundStyle(Fieldwork.secondary))
            }
            VStack(alignment: .leading, spacing: 2) {
              Text(s.title).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
              Text("\(s.pages) page\(s.pages == 1 ? "" : "s") · " + s.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(Fieldwork.secondary)
            }
          }
        }
        .swipeActions {
          Button("Delete", role: .destructive) { delete(s) }
          Button("Rename") { newTitle = s.title; renaming = s }.tint(Fieldwork.blue)
        }
      }
    } header: { Text("Hand drawings (\((store.site.sketches ?? []).count))") } footer: {
      Text("Name each sketch for what it shows (e.g. \u{201C}Pump room plan\u{201D}). Send to office puts them in the job's 07 SITE\\05 SKETCHES and next to the GA.")
    }
    .alert("What does this sketch show?", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("e.g. Pump room plan", text: $newTitle)
      Button("Save") {
        if let r = renaming, var l = store.site.sketches, let i = l.firstIndex(where: { $0.id == r.id }) {
          let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
          if !t.isEmpty { l[i].title = t; store.site.sketches = l; store.save() }
        }
        renaming = nil
      }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
    .sheet(item: $share) { s in ShareSheet(items: [s.url]) }
    .onAppear { store.reload() }
  }

  private func delete(_ s: SiteSketch) {
    SketchStore.delete(s, siteFolder: store.folder)
    store.site.sketches = (store.site.sketches ?? []).filter { $0.id != s.id }
    store.save()
  }
}


// MARK: - Adding hand drawings (scan, camera, photo library, Files)

struct PlainCamera: UIViewControllerRepresentable {
  var onDone: (UIImage?) -> Void
  func makeUIViewController(context: Context) -> UIImagePickerController {
    let v = UIImagePickerController()
    v.sourceType = .camera
    v.delegate = context.coordinator
    return v
  }
  func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
  func makeCoordinator() -> Coordinator { Coordinator(self) }
  final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    let parent: PlainCamera
    init(_ p: PlainCamera) { parent = p }
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
      parent.onDone(info[.originalImage] as? UIImage)
    }
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onDone(nil) }
  }
}

/// The four ways in, as a 2×2 grid of buttons. Saves into the site's sketches and asks for a name.
struct SketchAdder: View {
  @ObservedObject var store: SiteStore
  /// the area it's added from (room id), and a name to start the title with
  var area: String? = nil
  var areaName: String? = nil
  @State private var scanning = false
  @State private var camera = false
  @State private var picks: [PhotosPickerItem] = []
  @State private var importing = false
  @State private var renaming: SiteSketch?
  @State private var newTitle = ""
  @State private var working = false

  var body: some View {
    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
      tile("Scan drawing", "doc.viewfinder") { scanning = true }
        .disabled(!VNDocumentCameraViewController.isSupported)
      tile("Take photo", "camera") { camera = true }
        .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
      PhotosPicker(selection: $picks, maxSelectionCount: 20, matching: .images) {
        tileLabel("From photos", "photo.on.rectangle")
      }.buttonStyle(.plain)
      tile("From Files / PDF", "folder") { importing = true }
    }
    .overlay { if working { ProgressView().padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10)) } }
    .fullScreenCover(isPresented: $scanning) {
      DocumentScanner(onDone: { images in
        scanning = false
        add { try SketchStore.save(images, title: title(), siteFolder: store.folder) }
      }, onCancel: { scanning = false })
      .ignoresSafeArea()
    }
    .fullScreenCover(isPresented: $camera) {
      PlainCamera { img in
        camera = false
        if let img { add(source: "photo") { try SketchStore.save([img], title: title(), siteFolder: store.folder) } }
      }.ignoresSafeArea()
    }
    .onChange(of: picks) { _, items in
      guard !items.isEmpty else { return }
      picks = []
      working = true
      Task {
        var images: [UIImage] = []
        for it in items {
          if let d = try? await it.loadTransferable(type: Data.self), let img = UIImage(data: d) { images.append(img) }
        }
        working = false
        // each picked photo is its own drawing
        for (k, img) in images.enumerated() {
          add(source: "photo", ask: k == images.count - 1) { try SketchStore.save([img], title: title(), siteFolder: store.folder) }
        }
        if images.isEmpty { store.error = "Those photos couldn't be read." }
      }
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: true) { r in
      guard case .success(let urls) = r else { return }
      for (k, u) in urls.enumerated() {
        let ask = k == urls.count - 1
        if (UTType(filenameExtension: u.pathExtension)?.conforms(to: .pdf)) == true {
          add(source: "file", ask: ask) { try SketchStore.importPDF(u, title: title(u), siteFolder: store.folder) }
        } else {
          add(source: "file", ask: ask) {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            guard let d = try? Data(contentsOf: u), let img = UIImage(data: d) else { throw SiteError("\(u.lastPathComponent) couldn't be read.") }
            return try SketchStore.save([img], title: title(u), siteFolder: store.folder)
          }
        }
      }
    }
    .alert("What does this drawing show?", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("e.g. Pump room plan", text: $newTitle)
      Button("Save") {
        if let r = renaming, var l = store.site.sketches, let i = l.firstIndex(where: { $0.id == r.id }) {
          let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
          if !t.isEmpty { l[i].title = t; store.site.sketches = l; store.save() }
        }
        renaming = nil
      }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
  }

  private func title(_ file: URL? = nil) -> String {
    if let file { return file.deletingPathExtension().lastPathComponent }
    let list = store.site.sketches ?? []
    guard let areaName, !areaName.isEmpty else { return SketchStore.nextTitle(list) }
    var n = list.filter { $0.title.hasPrefix(areaName) }.count + 1
    while list.contains(where: { $0.title == "\(areaName) drawing \(n)" }) { n += 1 }
    return "\(areaName) drawing \(n)"
  }

  private func add(source: String = "scan", ask: Bool = true, _ make: () throws -> SiteSketch) {
    do {
      store.reload()
      var s = try make()
      s.area = area
      s.source = source
      var l = store.site.sketches ?? []
      l.append(s)
      store.site.sketches = l
      store.save()
      if ask {
        newTitle = s.title
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { renaming = s }
      }
    } catch { store.error = "The drawing couldn't be saved: " + error.localizedDescription }
  }

  private func tile(_ t: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { tileLabel(t, icon) }.buttonStyle(.plain)
  }

  private func tileLabel(_ t: String, _ icon: String) -> some View {
    VStack(spacing: 6) {
      Image(systemName: icon).font(.title3).foregroundStyle(Fieldwork.blue)
      Text(t).font(.caption.weight(.semibold)).foregroundStyle(Fieldwork.ink).multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity, minHeight: 64)
    .padding(.vertical, 6)
    .background(Fieldwork.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }
}

/// One row: thumbnail, name, pages and date; tap to open
struct SketchRow: View {
  let sketch: SiteSketch
  let folder: URL
  var body: some View {
    HStack(spacing: 12) {
      if let t = sketch.thumb, SiteIO.isSafeSketch(t), let img = UIImage(contentsOfFile: folder.appendingPathComponent(t).path) {
        Image(uiImage: img).resizable().scaledToFill().frame(width: 52, height: 52)
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      } else {
        RoundedRectangle(cornerRadius: 8).fill(Fieldwork.paper).frame(width: 52, height: 52)
          .overlay(Image(systemName: "doc").foregroundStyle(Fieldwork.secondary))
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(sketch.title).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
        Text("\(sketch.pages) page\(sketch.pages == 1 ? "" : "s") · " + sketch.createdAt.formatted(date: .abbreviated, time: .shortened))
          .font(.caption).foregroundStyle(Fieldwork.secondary)
      }
      Spacer(minLength: 0)
    }
  }
}

/// The area screen's "Hand drawings" card: add, list (this area's first), open, rename, delete
struct HandDrawingsCard: View {
  @StateObject private var store: SiteStore
  let areaID: String
  let areaName: String
  @State private var open: SiteSketch?
  @State private var deleting: SiteSketch?
  @State private var renaming: SiteSketch?
  @State private var newTitle = ""

  init(house: HouseProject, areaID: String, areaName: String) {
    _store = StateObject(wrappedValue: SiteStore.shared(houseURL: house.url, fallbackName: house.name))
    self.areaID = areaID
    self.areaName = areaName
  }

  private var list: [SiteSketch] {
    (store.site.sketches ?? []).sorted { a, b in
      let ai = a.area == areaID, bi = b.area == areaID
      return ai != bi ? ai : a.createdAt > b.createdAt
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        Image(systemName: "pencil.and.outline").font(.title3).foregroundStyle(Fieldwork.blue).frame(width: 28)
        VStack(alignment: .leading, spacing: 3) {
          Text("Hand drawings").font(.headline)
          Text("Saved with the site, in the backup zip, and sent to 07 SITE\\05 SKETCHES").font(.caption).foregroundStyle(Fieldwork.secondary)
        }
        Spacer(minLength: 0)
        Text("\(list.count)").font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.secondary)
      }
      SketchAdder(store: store, area: areaID, areaName: areaName)
      ForEach(list) { s in
        Button { open = s } label: { SketchRow(sketch: s, folder: store.folder) }
          .buttonStyle(.plain)
          .contextMenu {
            Button("Rename") { newTitle = s.title; renaming = s }
            Button("Delete", role: .destructive) { deleting = s }
          }
      }
      if list.contains(where: { $0.area != areaID }) {
        Text("Drawings from other areas are listed too. Press and hold one to rename or delete it.").font(.caption2).foregroundStyle(Fieldwork.secondary)
      }
    }
    .padding(14).frame(maxWidth: .infinity, alignment: .leading).clarityCard()
    .onAppear { store.reload() }
    .sheet(item: $open) { s in
      NavigationStack {
        SketchPDFView(url: store.folder.appendingPathComponent(s.file))
          .ignoresSafeArea(edges: .bottom)
          .navigationTitle(s.title)
          .navigationBarTitleDisplayMode(.inline)
          .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { open = nil } } }
      }
    }
    .confirmationDialog("Delete this drawing?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
      Button("Delete", role: .destructive) {
        if let d = deleting {
          store.reload()
          SketchStore.delete(d, siteFolder: store.folder)
          store.site.sketches = (store.site.sketches ?? []).filter { $0.id != d.id }
          store.save()
        }
        deleting = nil
      }
    }
    .alert("Rename drawing", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("e.g. Pump room plan", text: $newTitle)
      Button("Save") {
        store.reload()
        if let r = renaming, var l = store.site.sketches, let i = l.firstIndex(where: { $0.id == r.id }) {
          let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
          if !t.isEmpty { l[i].title = t; store.site.sketches = l; store.save() }
        }
        renaming = nil
      }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
    .alert("Couldn't save", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
      Button("OK") { store.error = nil }
    } message: { Text(store.error ?? "") }
  }
}

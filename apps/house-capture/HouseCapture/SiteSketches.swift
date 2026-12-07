import PDFKit
import SwiftUI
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
  @State private var scanning = false
  @State private var renaming: SiteSketch?
  @State private var newTitle = ""
  @State private var share: SiteShare?

  var body: some View {
    Section {
      Button {
        scanning = true
      } label: {
        Label {
          VStack(alignment: .leading, spacing: 2) {
            Text("Scan a site sketch").font(.headline)
            Text("Your paper drawing: the camera finds the page, flattens and crops it").font(.caption).foregroundStyle(Fieldwork.secondary)
          }
        } icon: { Image(systemName: "doc.viewfinder") }
      }
      .disabled(!VNDocumentCameraViewController.isSupported)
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
    } header: { Text("Site sketches (\((store.site.sketches ?? []).count))") } footer: {
      Text("Name each sketch for what it shows (e.g. \u{201C}Pump room plan\u{201D}). Send to office puts them in the job's 07 SITE\\05 SKETCHES and next to the GA.")
    }
    .fullScreenCover(isPresented: $scanning) {
      DocumentScanner(onDone: { images in
        scanning = false
        guard !images.isEmpty else { return }
        do {
          let s = try SketchStore.save(images, title: SketchStore.nextTitle(store.site.sketches ?? []), siteFolder: store.folder)
          var l = store.site.sketches ?? []
          l.append(s)
          store.site.sketches = l
          store.save()
          newTitle = s.title
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { renaming = s }
        } catch { store.error = "The sketch couldn't be saved: " + error.localizedDescription }
      }, onCancel: { scanning = false })
      .ignoresSafeArea()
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
  }

  private func delete(_ s: SiteSketch) {
    SketchStore.delete(s, siteFolder: store.folder)
    store.site.sketches = (store.site.sketches ?? []).filter { $0.id != s.id }
    store.save()
  }
}

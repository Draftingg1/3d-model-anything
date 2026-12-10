import SwiftUI
import SceneKit
import simd

/// Clarity Site style (Dec 2026 redesign): navy header, white cards on light paper, one accent per meaning.
/// Mock-ups: claude.ai artifact "Clarity Site app – new look mock-ups".
enum Fieldwork {
  // build 44: every colour has a light (Sun mode) and a dark (default) value
  private static func dyn(_ l: UInt32, _ d: UInt32, _ a: CGFloat = 1) -> Color {
    Color(UIColor { t in t.userInterfaceStyle == .dark ? hex(d, a) : hex(l, a) })
  }
  private static func hex(_ v: UInt32, _ a: CGFloat = 1) -> UIColor {
    UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
  }
  static let paper = dyn(0xF5F7FA, 0x0B1220)
  static let card = dyn(0xFFFFFF, 0x16213A)
  static let ink = dyn(0x0F172A, 0xE6EDF7)
  static let secondary = dyn(0x475569, 0x9FB0CC)
  /// main buttons and tags (white text on it)
  static let navy = dyn(0x1E3A5F, 0x1F6FB0)
  /// header bars (navy in Sun mode, page colour in dark)
  static let header = dyn(0x1E3A5F, 0x0B1220)
  static let blue = dyn(0x32578C, 0x38BDF8)
  static let green = dyn(0x047857, 0x4ADE80)
  static let amber = dyn(0xB45309, 0xFBBF24)
  static let red = dyn(0xB91C1C, 0xF87171)
  static let headerText = dyn(0xBFD0E6, 0x9FB0CC)
  static let mint = Color(red: 0.431, green: 0.906, blue: 0.718)       // #6EE7B7 "good" on dark
  static let glass = Color(red: 0.043, green: 0.071, blue: 0.125).opacity(0.85) // dark panels over the camera
  /// main accent (name kept for the scan code)
  static let orange = navy
  static let rule = dyn(0xE4E7EB, 0x22304D)
  static let uiPaper = UIColor { t in t.userInterfaceStyle == .dark ? hex(0x0B1220) : hex(0xF5F7FA) }
}

/// Sun mode: high-contrast light for bright sun; dark is the default
enum ClarityTheme {
  static let key = "sunMode"
}

/// white card: 14 pt corners, faint shadow
struct ClarityCard: ViewModifier {
  func body(content: Content) -> some View {
    content
      .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .shadow(color: Fieldwork.ink.opacity(0.07), radius: 1.5, x: 0, y: 1)
  }
}

extension View {
  func clarityCard() -> some View { modifier(ClarityCard()) }
  /// list screens in the Clarity look: paper background, blue buttons
  func clarityScreen() -> some View {
    self.scrollContentBackground(.hidden).background(Fieldwork.paper).tint(Fieldwork.blue)
  }
  /// navy navigation bar with white title and buttons (home and site screens)
  func clarityNavyBar() -> some View {
    self.toolbarBackground(Fieldwork.header, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(.dark, for: .navigationBar)
  }
}

struct ClaritySectionLabel: View {
  let text: String
  var body: some View {
    Text(text.uppercased()).font(.footnote.weight(.semibold)).tracking(1)
      .foregroundStyle(Fieldwork.secondary).padding(.leading, 4)
  }
}

/// small pill on the navy header
struct ClarityChip: View {
  let text: String
  var systemImage: String? = nil
  var tint: Color = .white
  var body: some View {
    HStack(spacing: 6) {
      if let systemImage { Image(systemName: systemImage).foregroundStyle(tint) }
      Text(text).lineLimit(1)
    }
    .font(.footnote).foregroundStyle(.white)
    .padding(.horizontal, 10).padding(.vertical, 5)
    .background(Color.white.opacity(0.14), in: Capsule())
  }
}

/// small coloured label: PUMP, 3D MODEL
struct ClarityTag: View {
  let text: String
  var color: Color = Fieldwork.navy
  var body: some View {
    Text(text.uppercased()).font(.caption.weight(.bold)).tracking(0.5)
      .foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 3)
      .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
  }
}

/// big square-ish button: icon above the words
struct ClarityTileButtonStyle: ButtonStyle {
  var filled = true
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.body.weight(.semibold))
      .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
      .padding(.horizontal, 14)
      .foregroundStyle(filled ? Color.white : Fieldwork.blue)
      .background(filled ? Fieldwork.navy : Fieldwork.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Fieldwork.blue, lineWidth: filled ? 0 : 1.5))
      .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
  }
}

struct ClarityTileLabel: View {
  let title: String
  let systemImage: String
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Image(systemName: systemImage).font(.title2)
      Text(title).multilineTextAlignment(.leading)
    }
  }
}

/// number + word, in a card
struct ClarityStat: View {
  let value: String
  let label: String
  var body: some View {
    VStack(spacing: 2) {
      Text(value).font(.title2.weight(.bold)).monospacedDigit().foregroundStyle(Fieldwork.ink)
      Text(label).font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }
    .frame(maxWidth: .infinity).padding(.vertical, 10)
    .clarityCard()
    .accessibilityElement(children: .combine)
  }
}

struct ClarityProgressBar: View {
  let fraction: Double
  var tint: Color = Fieldwork.green
  var height: CGFloat = 8
  var body: some View {
    GeometryReader { g in
      ZStack(alignment: .leading) {
        Capsule().fill(Fieldwork.rule)
        Capsule().fill(tint).frame(width: g.size.width * CGFloat(min(max(fraction, 0), 1)))
      }
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }
}

struct FieldworkButtonStyle: ButtonStyle {
  var filled = true
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.body.weight(.semibold))
      .frame(maxWidth: .infinity, minHeight: 54)
      .padding(.horizontal, 12)
      .foregroundStyle(filled ? Color.white : Fieldwork.orange)
      .background(filled ? Fieldwork.orange : .clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Fieldwork.orange, lineWidth: filled ? 0 : 1))
      .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
  }
}

struct FieldworkEyebrow: View {
  let text: String
  var body: some View {
    Text(text.uppercased()).font(.system(.caption, design: .monospaced)).tracking(2)
      .foregroundStyle(Fieldwork.secondary)
  }
}

struct FieldworkRule: View {
  var body: some View { Rectangle().fill(Fieldwork.rule).frame(height: 0.5).accessibilityHidden(true) }
}

struct FieldworkCorners: Shape {
  func path(in r: CGRect) -> Path {
    var p = Path()
    let d: CGFloat = 14
    for (x, y, sx, sy) in [(r.minX,r.minY,1.0,1.0),(r.maxX,r.minY,-1.0,1.0),(r.minX,r.maxY,1.0,-1.0),(r.maxX,r.maxY,-1.0,-1.0)] {
      p.move(to: CGPoint(x: x, y: y + sy*d)); p.addLine(to: CGPoint(x: x,y: y)); p.addLine(to: CGPoint(x: x+sx*d,y: y))
    }
    return p
  }
}

struct FieldworkThumbnail: View {
  let folder: URL?
  let index: Int
  @State private var image: UIImage?
  @State private var loaded = false
  var body: some View {
    ZStack {
      if let image { Image(uiImage: image).resizable().scaledToFit() }
      else if loaded {
        VStack(spacing: 8) {
          Image(systemName: "cube.transparent").font(.largeTitle.weight(.ultraLight))
          Text("No preview yet").font(.caption)
        }.foregroundStyle(Fieldwork.secondary)
      } else { ProgressView().tint(Fieldwork.orange) }
    }
    .task(id: "\(folder?.path ?? "")/\(index)") {
      image = nil; loaded = false
      if let folder {
        let result = await FieldworkThumbnails.shared.image(folder: folder, index: index)
        guard !Task.isCancelled else { return }
        image = result
      }
      loaded = true
    }
    .accessibilityHidden(true)
  }
}

/// Serialize thumbnail work so a library never loads several full meshes concurrently.
/// Cache only small rendered images, not scenes or mesh buffers.
actor FieldworkThumbnails {
  static let shared = FieldworkThumbnails()
  private let cache = NSCache<NSString, UIImage>()
  init() { cache.totalCostLimit = 24 * 1024 * 1024 }
  func image(folder: URL, index: Int) -> UIImage? {
    let meshURL = folder.appendingPathComponent("mesh/room-\(index).ply")
    let colorURL = folder.appendingPathComponent("mesh/room-\(index)-colors.bin")
    let modelURL = folder.appendingPathComponent("rooms/room-\(index).usdz")
    let dates = [meshURL, colorURL, modelURL].map { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0 }
    let key = "\(folder.path)/\(index)/\(dates)" as NSString
    if let image = cache.object(forKey: key) { return image }
    let image: UIImage? = autoreleasepool {
      let scene = SCNScene()
      let content = SCNNode()
      scene.rootNode.addChildNode(content)
      var lo = SIMD3<Float>(repeating: -1), hi = SIMD3<Float>(repeating: 1)
      if let mesh = try? PLYMesh.load(url: meshURL) {
        let room = PreviewRoom(session: 0, index: index, name: "", mesh: meshURL, usdz: nil)
        let asset = MeshAsset(room: room, mesh: mesh)
        lo = asset.insideMin; hi = asset.insideMax
        var sources = [asset.vertexSource, asset.normalSource]
        let colors = mesh.loadCachedColors()
        if let colors { sources.append(MeshAsset.colorSource(colors, count: mesh.vertexCount)) }
        let element = SCNGeometryElement(indices: asset.inside, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = colors == nil ? UIColor(red: 0.69, green: 0.65, blue: 0.57, alpha: 1) : UIColor.white
        material.lightingModel = colors == nil ? .lambert : .constant
        material.isDoubleSided = false
        geometry.materials = [material]
        content.addChildNode(SCNNode(geometry: geometry))
      } else if let model = try? SCNScene(url: modelURL) {
        for node in model.rootNode.childNodes { content.addChildNode(node) }
        let bounds = content.boundingBox
        lo = SIMD3(bounds.min.x, bounds.min.y, bounds.min.z); hi = SIMD3(bounds.max.x, bounds.max.y, bounds.max.z)
      } else { return nil }
      let center = (lo + hi) / 2
      let extent = max(1, simd_length(hi - lo))
      let camera = SCNNode(); camera.camera = SCNCamera()
      camera.camera?.usesOrthographicProjection = true
      camera.camera?.orthographicScale = Double(extent * 0.43)
      camera.camera?.zFar = Double(extent * 8)
      camera.simdPosition = center + SIMD3(extent, extent * 0.9, extent)
      camera.look(at: SCNVector3(center.x, center.y, center.z))
      scene.rootNode.addChildNode(camera)
      let light = SCNNode(); light.light = SCNLight(); light.light?.type = .ambient; light.light?.intensity = 700
      scene.rootNode.addChildNode(light)
      let sun = SCNNode(); sun.light = SCNLight(); sun.light?.type = .omni; sun.light?.intensity = 700
      sun.simdPosition = camera.simdPosition; scene.rootNode.addChildNode(sun)
      let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
      renderer.scene = scene; renderer.pointOfView = camera
      return renderer.snapshot(atTime: 0, with: CGSize(width: 440, height: 360), antialiasingMode: .multisampling4X)
    }
    if let image { cache.setObject(image, forKey: key, cost: 440 * 360 * 4) }
    return image
  }
}

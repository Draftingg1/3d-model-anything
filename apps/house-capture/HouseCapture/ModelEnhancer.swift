//
//  ModelEnhancer.swift
//  "Sharpen model (AI)": makes an area's 3D model finer from its own photos, on the phone.
//
//  1. Every photo goes through Depth Anything V2 (Apple's Core ML version, bundled as
//     Models/DepthAnythingV2SmallF16.mlmodelc by the Codemagic build). That gives fine detail
//     (grates, rods, flanges, brick joints) but not the right scale or overall shape.
//  2. The LiDAR mesh seen from the same photo gives the scale and the shape. A guided filter
//     fits the AI depth to the LiDAR locally (within ~1 cm of it), keeping the AI's edges.
//  3. The saved LiDAR frames + these photo depth maps are fused into a finer mesh (8 mm grid
//     instead of 12 mm) with the same DepthFusion the live scan uses.
//  4. Flat walls and floors are recognised (RANSAC planes) and snapped flat.
//
//  The original mesh is kept as mesh/room-N-fused-lidar.ply; the new one replaces
//  mesh/room-N-fused.ply, so the viewer, colouring, sharing and Send to office use it
//  without other changes. "Undo" puts the original back.
//  Tested first on a desktop copy of the same steps with the Braai scan (8 Dec 2026).
//

import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ImageIO
import os
import simd

// MARK: - The AI depth model

enum DepthAI {
  static let name = "DepthAnythingV2SmallF16"
  static var modelURL: URL? {
    Bundle.main.url(forResource: name, withExtension: "mlmodelc", subdirectory: "Models")
      ?? Bundle.main.url(forResource: name, withExtension: "mlmodelc")
  }
  static var available: Bool { modelURL != nil }

  private static let lock = NSLock()
  private static var cached: MLModel?

  static func model() throws -> MLModel {
    lock.lock(); defer { lock.unlock() }
    if let cached { return cached }
    guard let url = modelURL else { throw SiteError("The AI depth model isn't in this build of the app.") }
    let cfg = MLModelConfiguration()
    cfg.computeUnits = .all
    let m = try MLModel(contentsOf: url, configuration: cfg)
    cached = m
    return m
  }

  /// relative depth for one image at the model's own size (row-major, top row first)
  static func run(_ image: CGImage) throws -> (w: Int, h: Int, v: [Float]) {
    let m = try model()
    let inputs = m.modelDescription.inputDescriptionsByName
    guard let inName = inputs["image"] != nil ? "image" : inputs.keys.first,
          let c = inputs[inName]?.imageConstraint else { throw SiteError("The AI depth model has an unexpected input.") }
    let W = c.pixelsWide, H = c.pixelsHigh
    let argb = c.pixelFormatType == kCVPixelFormatType_32ARGB
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [kCVPixelBufferCGImageCompatibilityKey as String: true, kCVPixelBufferCGBitmapContextCompatibilityKey as String: true]
    CVPixelBufferCreate(kCFAllocatorDefault, W, H, argb ? kCVPixelFormatType_32ARGB : kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
    guard let buf = pb else { throw SiteError("Couldn't make the image for the AI depth model.") }
    CVPixelBufferLockBaseAddress(buf, [])
    let info = CGImageAlphaInfo.noneSkipFirst.rawValue | (argb ? CGBitmapInfo.byteOrder32Big.rawValue : CGBitmapInfo.byteOrder32Little.rawValue)
    if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: W, height: H, bitsPerComponent: 8,
                           bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) {
      ctx.interpolationQuality = .high
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    let out = try m.prediction(from: MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(pixelBuffer: buf)]))
    let outputs = m.modelDescription.outputDescriptionsByName
    guard let outName = outputs["depth"] != nil ? "depth" : outputs.keys.first, let fv = out.featureValue(for: outName) else {
      throw SiteError("The AI depth model gave no depth.")
    }
    if let ob = fv.imageBufferValue { return read(ob) }
    if let arr = fv.multiArrayValue {
      let shape = arr.shape.map(\.intValue)
      let h = shape.count >= 2 ? shape[shape.count - 2] : 1, w = shape.last ?? arr.count
      var v = [Float](repeating: 0, count: w * h)
      for i in 0..<min(v.count, arr.count) { v[i] = arr[i].floatValue }
      return (w, h, v)
    }
    throw SiteError("The AI depth model gave an unexpected result.")
  }

  private static func read(_ b: CVPixelBuffer) -> (w: Int, h: Int, v: [Float]) {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
    var v = [Float](repeating: 0, count: w * h)
    guard let base = CVPixelBufferGetBaseAddress(b) else { return (w, h, v) }
    let fmt = CVPixelBufferGetPixelFormatType(b)
    for y in 0..<h {
      let line = base.advanced(by: y * row)
      for x in 0..<w {
        switch fmt {
        case kCVPixelFormatType_OneComponent16Half, kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DisparityFloat16:
          v[y * w + x] = Float(Float16(bitPattern: line.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)))
        case kCVPixelFormatType_OneComponent32Float, kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_DisparityFloat32:
          v[y * w + x] = line.loadUnaligned(fromByteOffset: x * 4, as: Float.self)
        case kCVPixelFormatType_OneComponent16:
          v[y * w + x] = Float(line.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)) / 65535
        default:
          v[y * w + x] = Float(line.loadUnaligned(fromByteOffset: x, as: UInt8.self)) / 255
        }
      }
    }
    return (w, h, v)
  }
}

// MARK: - Prompt Depth Anything (LiDAR-prompted depth)

/// Prompt Depth Anything small (Apache-2.0, github.com/DepthAnything/PromptDA), converted to Core ML at build time
/// (tools/convert_promptda.py). Takes the 640×480 camera frame (resized to 630×476) plus the raw 256×192 LiDAR
/// depth as a "prompt", and gives depth in metres at 630×476.
enum PromptDepth {
  static let name = "PromptDA"
  static let W = 630, H = 476, LW = 256, LH = 192
  static var modelURL: URL? {
    Bundle.main.url(forResource: name, withExtension: "mlmodelc", subdirectory: "Models")
      ?? Bundle.main.url(forResource: name, withExtension: "mlmodelc")
  }
  static var available: Bool { modelURL != nil }
  private static let lock = NSLock()
  private static var cached: MLModel?

  static func model() throws -> MLModel {
    lock.lock(); defer { lock.unlock() }
    if let cached { return cached }
    guard let url = modelURL else { throw SiteError("The AI depth model isn't in this build of the app.") }
    let cfg = MLModelConfiguration()
    cfg.computeUnits = .all
    let m = try MLModel(contentsOf: url, configuration: cfg)
    cached = m
    return m
  }

  /// depth (metres, row-major W×H) for one camera frame and its LiDAR depth (LW×LH, metres)
  static func run(_ image: CGImage, lidar: [Float]) throws -> [Float] {
    let m = try model()
    let img = try MLMultiArray(shape: [1, 3, NSNumber(value: H), NSNumber(value: W)], dataType: .float32)
    var rgba = [UInt8](repeating: 0, count: W * H * 4)
    let ok: Bool = rgba.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(data: buf.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
      ctx.interpolationQuality = .high
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: W, height: H))
      return true
    }
    guard ok else { throw SiteError("Couldn't read a camera frame.") }
    let n = W * H
    let ip = img.dataPointer.assumingMemoryBound(to: Float.self)
    for i in 0..<n {
      ip[i] = Float(rgba[i * 4]) / 255
      ip[n + i] = Float(rgba[i * 4 + 1]) / 255
      ip[2 * n + i] = Float(rgba[i * 4 + 2]) / 255
    }
    let pr = try MLMultiArray(shape: [1, 1, NSNumber(value: LH), NSNumber(value: LW)], dataType: .float32)
    let pp = pr.dataPointer.assumingMemoryBound(to: Float.self)
    for i in 0..<(LW * LH) { let v = i < lidar.count ? lidar[i] : 0; pp[i] = (v.isFinite && v > 0 && v < 10) ? v : 0 }
    let out = try m.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: img),
                                                                             "lidar": MLFeatureValue(multiArray: pr)]))
    guard let arr = out.featureValue(for: "depth")?.multiArrayValue else { throw SiteError("The AI depth model gave no depth.") }
    // read with the array's own strides (rows may be padded)
    let st = arr.strides.map(\.intValue), sh = arr.shape.map(\.intValue)
    guard sh.count == 4, sh[2] == H, sh[3] == W else { throw SiteError("The AI depth model gave an unexpected size.") }
    var z = [Float](repeating: 0, count: n)
    switch arr.dataType {
    case .float16:
      let p = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
      for y in 0..<H { for x in 0..<W { z[y * W + x] = Float(Float16(bitPattern: p[y * st[2] + x * st[3]])) } }
    case .double:
      let p = arr.dataPointer.assumingMemoryBound(to: Double.self)
      for y in 0..<H { for x in 0..<W { z[y * W + x] = Float(p[y * st[2] + x * st[3]]) } }
    default:
      let p = arr.dataPointer.assumingMemoryBound(to: Float.self)
      for y in 0..<H { for x in 0..<W { z[y * W + x] = p[y * st[2] + x * st[3]] } }
    }
    return z
  }
}

// MARK: - The sharpen pass

enum ModelEnhancer {
  static let voxel: Float = 0.008
  static let workW = 640
  /// memory left (bytes) that Sharpen keeps free for building the mesh at the end
  static let memoryReserve = 1_000 * 1_048_576

  struct Report: Codable {
    var date: Date
    var photos: Int
    var depthFrames: Int
    var planes: Int
    var floors: Int
    var walls: Int
    var seconds: Double
    var vertices: Int
    var faces: Int
  }

  static func backup(_ room: Int) -> String { "mesh/room-\(room)-fused-lidar.ply" }
  static func current(_ room: Int) -> String { "mesh/room-\(room)-fused.ply" }
  static func reportFile(_ room: Int) -> String { "mesh/room-\(room)-sharpened.json" }

  static func isSharpened(_ bundle: ScanBundle, room: Int) -> Bool {
    FileManager.default.fileExists(atPath: bundle.file(backup(room)).path)
  }
  static func report(_ bundle: ScanBundle, room: Int) -> Report? {
    guard let d = try? Data(contentsOf: bundle.file(reportFile(room))) else { return nil }
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    return try? dec.decode(Report.self, from: d)
  }

  /// puts the original LiDAR mesh back
  static func undo(_ bundle: ScanBundle, room: Int) throws {
    let fm = FileManager.default
    let b = bundle.file(backup(room)), c = bundle.file(current(room))
    guard fm.fileExists(atPath: b.path) else { return }
    try? fm.removeItem(at: c)
    try fm.moveItem(at: b, to: c)
    try? fm.removeItem(at: bundle.file("mesh/room-\(room)-fused-colors.bin"))
    try? fm.removeItem(at: bundle.file(reportFile(room)))
    // the moved file keeps its old date: touch it so colour caches made for the sharp mesh are redone
    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: c.path)
  }

  /// Areas scanned with "Fine on" off (the default since build 35) have no fine mesh yet: it is built
  /// here from the saved LiDAR depth frames, after the scan, when the phone has memory to spare.
  static func needsFineMesh(_ bundle: ScanBundle, room: Int) -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: bundle.file(current(room)).path) || fm.fileExists(atPath: bundle.file(backup(room)).path) { return false }
    return bundle.depthFrames.contains { $0.room == room }
  }

  private static let buildLock = NSLock()
  private static var building = Set<String>()

  static func buildFineMesh(bundle: ScanBundle, room: Int, progress: @escaping @Sendable (Double) -> Void) throws {
    let key = bundle.url.path + "#\(room)"
    buildLock.lock()
    if building.contains(key) { buildLock.unlock(); return }
    building.insert(key); buildLock.unlock()
    defer { buildLock.lock(); building.remove(key); buildLock.unlock() }
    let frames = bundle.depthFrames.filter { $0.room == room && $0.transform.count == 16 && $0.intrinsics.count == 9 }
    guard !frames.isEmpty else { return }
    let fusion = DepthFusion()
    for (k, f) in frames.enumerated() {
      if k % 10 == 0 { progress(0.9 * Double(k) / Double(frames.count)) }
      autoreleasepool {
        guard let d = loadDepth(bundle, f) else { return }
        let i = f.intrinsics
        fusion.integrate(depth: d.depth, conf: d.conf, width: f.width, height: f.height,
                         fx: i[0], fy: i[4], cx: i[6], cy: i[7], pose: matrix(f.transform), weight: 1)
      }
    }
    let tmp = bundle.file("mesh/room-\(room)-fusing.ply")
    let counts = try fusion.exportPLYAndRelease(to: tmp)
    guard counts.faces > 0 else { try? FileManager.default.removeItem(at: tmp); return }
    try? FileManager.default.removeItem(at: bundle.file(current(room)))
    try FileManager.default.moveItem(at: tmp, to: bundle.file(current(room)))
    progress(1)
  }

  static func run(bundle: ScanBundle, room: Int,
                  progress: @escaping @Sendable (Double, String) -> Void,
                  isCancelled: @escaping @Sendable () -> Bool) throws -> Report {
    let t0 = Date()
    let fm = FileManager.default
    guard PromptDepth.available else { throw SiteError("The AI depth model isn't in this build of the app.") }
    progress(0.01, "Reading the scan…")
    // every second LiDAR frame that has its camera picture saved with it
    let frames = bundle.depthFrames.enumerated()
      .filter { $0.element.room == room && $0.element.transform.count == 16 && $0.element.rgb != nil && ($0.element.rgbIntrinsics?.count ?? 0) == 9 }
      .map(\.element)
    let picked = frames.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
    guard !picked.isEmpty else { throw SiteError("This area has no camera frames saved with its LiDAR, so it can't be sharpened.") }
    let fusion = DepthFusion(voxel: voxel, trunc: 0.035, maxBlocks: 120_000)

    // each frame: AI depth guided by its own LiDAR, cleaned against the LiDAR, then fused
    var used = 0, stoppedEarly = false
    for (k, f) in picked.enumerated() {
      if isCancelled() { throw CancellationError() }
      if k % 5 == 0 { progress(0.02 + 0.85 * Double(k) / Double(picked.count), "AI depth: frame \(k + 1) of \(picked.count)") }
      // keep headroom for building the mesh: stop adding frames when the phone runs low
      if os_proc_available_memory() < memoryReserve { stoppedEarly = true; break }
      try autoreleasepool {
        guard let rgb = f.rgb, let K = f.rgbIntrinsics, let d = loadDepth(bundle, f),
              let src = CGImageSourceCreateWithURL(bundle.file(rgb) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
        let W = cg.width, H = cg.height
        guard f.width == PromptDepth.LW, f.height == PromptDepth.LH else { return }
        let ai = try PromptDepth.run(cg, lidar: d.depth)
        let z = resize(ai, PromptDepth.W, PromptDepth.H, W, H)
        let clean = cleanDepth(z, W, H, lidar: d.depth, conf: d.conf, lw: f.width, lh: f.height)
        fusion.integrate(depth: clean, conf: nil, width: W, height: H, fx: K[0], fy: K[4], cx: K[6], cy: K[7],
                         pose: matrix(f.transform), weight: 1)
        used += 1
      }
    }
    guard used > 0 else { throw SiteError(stoppedEarly ? "The phone is low on memory. Close other apps and try again." : "None of the camera frames could be read.") }
    if stoppedEarly { progress(0.87, "Phone memory low: using \(used) of \(picked.count) frames") }

    // 3. the new mesh
    progress(0.88, "Building the sharper model…")
    let tmp = bundle.file("mesh/room-\(room)-sharpening.ply")
    let counts = try fusion.exportPLYAndRelease(to: tmp)
    guard counts.faces > 1000 else { try? fm.removeItem(at: tmp); throw SiteError("The sharper model came out empty; the original is kept.") }

    // 4. flat walls and floors
    progress(0.94, "Finding walls and floors…")
    let planes = (try? snapPlanes(tmp)) ?? (0, 0, 0)

    // swap in: keep the original once
    if !fm.fileExists(atPath: bundle.file(backup(room)).path), fm.fileExists(atPath: bundle.file(current(room)).path) {
      try fm.moveItem(at: bundle.file(current(room)), to: bundle.file(backup(room)))
    } else {
      try? fm.removeItem(at: bundle.file(current(room)))
    }
    try fm.moveItem(at: tmp, to: bundle.file(current(room)))
    try? fm.removeItem(at: bundle.file("mesh/room-\(room)-fused-colors.bin"))
    let r = Report(date: Date(), photos: used, depthFrames: used, planes: planes.0, floors: planes.1, walls: planes.2,
                   seconds: Date().timeIntervalSince(t0), vertices: counts.vertices, faces: counts.faces)
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted]
    try? enc.encode(r).write(to: bundle.file(reportFile(room)))
    progress(1, "Done")
    return r
  }

  // MARK: helpers

  static func matrix(_ t: [Float]) -> simd_float4x4 {
    simd_float4x4(columns: (SIMD4(t[0], t[1], t[2], t[3]), SIMD4(t[4], t[5], t[6], t[7]),
                            SIMD4(t[8], t[9], t[10], t[11]), SIMD4(t[12], t[13], t[14], t[15])))
  }

  /// Drops AI depth that can't be trusted: flying pixels at depth edges, pixels that disagree with the LiDAR
  /// (2-4 cm where the LiDAR is confident, more where it isn't), and far-off pixels with no LiDAR at all.
  static func cleanDepth(_ z: [Float], _ w: Int, _ h: Int, lidar: [Float], conf: [UInt8], lw: Int, lh: Int) -> [Float] {
    var out = z
    let r = 2
    for y in 0..<h {
      let ly = min(lh - 1, y * lh / h)
      for x in 0..<w {
        let i = y * w + x, v = z[i]
        guard v > 0.25, v < 4 else { out[i] = 0; continue }
        var lo = v, hi = v
        for yy in max(0, y - r)...min(h - 1, y + r) {
          for xx in max(0, x - r)...min(w - 1, x + r) { let q = z[yy * w + xx]; lo = min(lo, q); hi = max(hi, q) }
        }
        if hi - lo > 0.04 * v + 0.02 { out[i] = 0; continue }   // edge: flying pixel
        let li = ly * lw + min(lw - 1, x * lw / w)
        let zl = lidar[li], c = conf[li]
        if zl.isFinite, zl > 0.2, zl < 5 {
          let tol: Float = c >= 2 ? 0.04 + 0.02 * zl : 0.12 + 0.05 * zl
          if abs(v - zl) > tol { out[i] = 0 }
        } else if v >= 2 {
          out[i] = 0
        }
      }
    }
    return out
  }

  /// a saved LiDAR frame: Float16 metres (raw DEFLATE in .f16z) + confidence
  static func loadDepth(_ bundle: ScanBundle, _ f: DepthRecorder.Record) -> (depth: [Float], conf: [UInt8])? {
    let n = f.width * f.height
    guard var raw = try? Data(contentsOf: bundle.file(f.file)) else { return nil }
    if raw.count != n * 2 {
      guard let inflated = try? (raw as NSData).decompressed(using: .zlib) as Data, inflated.count == n * 2 else { return nil }
      raw = inflated
    }
    var d = [Float](repeating: 0, count: n)
    raw.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
      for i in 0..<n { d[i] = Float(Float16(bitPattern: b.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))) }
    }
    var c = [UInt8](repeating: 2, count: n)
    if let cd = try? Data(contentsOf: bundle.file(f.confidence)), cd.count == n { c = [UInt8](cd) }
    return (d, c)
  }

  static func resize(_ a: [Float], _ w: Int, _ h: Int, _ W: Int, _ H: Int) -> [Float] {
    var out = [Float](repeating: 0, count: W * H)
    guard w > 1, h > 1 else { return out }
    let sx = Float(w) / Float(W), sy = Float(h) / Float(H)
    for y in 0..<H {
      let fy = max(0, min(Float(h - 1), (Float(y) + 0.5) * sy - 0.5))
      let y0 = Int(fy), y1 = min(h - 1, y0 + 1), ty = fy - Float(y0)
      for x in 0..<W {
        let fx = max(0, min(Float(w - 1), (Float(x) + 0.5) * sx - 0.5))
        let x0 = Int(fx), x1 = min(w - 1, x0 + 1), tx = fx - Float(x0)
        let top = a[y0 * w + x0] * (1 - tx) + a[y0 * w + x1] * tx
        let bot = a[y1 * w + x0] * (1 - tx) + a[y1 * w + x1] * tx
        out[y * W + x] = top * (1 - ty) + bot * ty
      }
    }
    return out
  }

  /// distance along the view (metres) to the LiDAR mesh for every pixel, 0 = nothing there
  static func rasterDepth(_ mesh: PLYMesh, pose: simd_float4x4, fx: Float, fy: Float, cx: Float, cy: Float, w: Int, h: Int) -> [Float] {
    let w2c = pose.inverse
    let n = mesh.vertexCount
    var su = [Float](repeating: 0, count: n), sv = [Float](repeating: 0, count: n), sd = [Float](repeating: -1, count: n)
    mesh.positions.withUnsafeBufferPointer { p in
      for i in 0..<n {
        let q = w2c * SIMD4<Float>(p[3 * i], p[3 * i + 1], p[3 * i + 2], 1)
        let d = -q.z
        sd[i] = d
        if d > 0.05 { su[i] = cx + fx * q.x / d; sv[i] = cy - fy * q.y / d }
      }
    }
    var z = [Float](repeating: .infinity, count: w * h)
    let idx = mesh.indices
    var t = 0
    while t + 2 < idx.count {
      let a = Int(idx[t]), b = Int(idx[t + 1]), c = Int(idx[t + 2])
      t += 3
      let da = sd[a], db = sd[b], dc = sd[c]
      guard da > 0.1, db > 0.1, dc > 0.1, da < 6, db < 6, dc < 6 else { continue }
      let ax = su[a], ay = sv[a], bx = su[b], by = sv[b], cx2 = su[c], cy2 = sv[c]
      let minX = max(0, Int(min(ax, bx, cx2).rounded(.down))), maxX = min(w - 1, Int(max(ax, bx, cx2).rounded(.up)))
      let minY = max(0, Int(min(ay, by, cy2).rounded(.down))), maxY = min(h - 1, Int(max(ay, by, cy2).rounded(.up)))
      guard minX <= maxX, minY <= maxY, maxX - minX < 400, maxY - minY < 400 else { continue }
      let area = (bx - ax) * (cy2 - ay) - (by - ay) * (cx2 - ax)
      guard abs(area) > 1e-6 else { continue }
      let ia = 1 / da, ib = 1 / db, ic = 1 / dc
      for y in minY...maxY {
        let py = Float(y) + 0.5
        for x in minX...maxX {
          let px = Float(x) + 0.5
          let w0 = ((bx - px) * (cy2 - py) - (by - py) * (cx2 - px)) / area
          let w1 = ((cx2 - px) * (ay - py) - (cy2 - py) * (ax - px)) / area
          let w2 = 1 - w0 - w1
          guard w0 >= 0, w1 >= 0, w2 >= 0 else { continue }
          let d = 1 / (w0 * ia + w1 * ib + w2 * ic)
          if d < z[y * w + x] { z[y * w + x] = d }
        }
      }
    }
    for i in 0..<z.count where !z[i].isFinite { z[i] = 0 }
    return z
  }

  /// mean over a (2r+1)² window (summed-area table; the window shrinks at the edges)
  static func box(_ a: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
    let W1 = w + 1
    var s = [Double](repeating: 0, count: W1 * (h + 1))
    for y in 0..<h {
      var row = 0.0
      for x in 0..<w { row += Double(a[y * w + x]); s[(y + 1) * W1 + x + 1] = s[y * W1 + x + 1] + row }
    }
    var out = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
      let y0 = max(0, y - r), y1 = min(h - 1, y + r)
      for x in 0..<w {
        let x0 = max(0, x - r), x1 = min(w - 1, x + r)
        let sum = s[(y1 + 1) * W1 + x1 + 1] - s[y0 * W1 + x1 + 1] - s[(y1 + 1) * W1 + x0] + s[y0 * W1 + x0]
        out[y * w + x] = Float(sum / Double((x1 - x0 + 1) * (y1 - y0 + 1)))
      }
    }
    return out
  }

  /// LiDAR gives the shape and the scale, the AI gives the edges and fine detail (guided filter, radius 24 px at 640 wide)
  static func guided(_ disp: [Float], _ ref: [Float], _ w: Int, _ h: Int, r: Int = 24, eps: Float = 1e-4) -> [Float] {
    let n = w * h
    var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
    for v in disp { lo = min(lo, v); hi = max(hi, v) }
    let span = max(hi - lo, 1e-9)
    var g = [Float](repeating: 0, count: n), m = [Float](repeating: 0, count: n), inv = [Float](repeating: 0, count: n)
    var gm = g, im = g, gim = g, ggm = g
    for i in 0..<n {
      g[i] = (disp[i] - lo) / span
      if ref[i] > 0.15 && ref[i] < 4 { m[i] = 1; inv[i] = 1 / ref[i] }
      gm[i] = g[i] * m[i]; im[i] = inv[i] * m[i]; gim[i] = g[i] * inv[i] * m[i]; ggm[i] = g[i] * g[i] * m[i]
    }
    let N = box(m, w, h, r), bg = box(gm, w, h, r), bi = box(im, w, h, r), bgi = box(gim, w, h, r), bgg = box(ggm, w, h, r)
    var a = [Float](repeating: 0, count: n), b = a
    for i in 0..<n {
      let k = N[i] + 1e-6
      let mg = bg[i] / k, mi = bi[i] / k
      let cov = bgi[i] / k - mg * mi, vr = bgg[i] / k - mg * mg
      a[i] = cov / (vr + eps); b[i] = mi - a[i] * mg
    }
    let A = box(a, w, h, r), B = box(b, w, h, r)
    var z = [Float](repeating: 0, count: n)
    for i in 0..<n {
      let o = A[i] * g[i] + B[i]
      z[i] = (o > 0.25 && N[i] >= 0.3) ? 1 / o : 0 // beyond 4 m, or too far from any LiDAR reading
    }
    return z
  }

  /// RANSAC planes on the new mesh; walls and floors are snapped flat. Returns (planes, floors, walls).
  static func snapPlanes(_ url: URL) throws -> (Int, Int, Int) {
    var data = try Data(contentsOf: url)
    guard let end = data.range(of: Data("end_header\n".utf8)) else { return (0, 0, 0) }
    let header = String(decoding: data[0..<end.lowerBound], as: UTF8.self)
    guard header.contains("property float nz"),
          let line = header.split(separator: "\n").first(where: { $0.hasPrefix("element vertex ") }),
          let nv = Int(line.split(separator: " ").last ?? "") , nv > 1000 else { return (0, 0, 0) }
    let base = end.upperBound - data.startIndex
    var P = [SIMD3<Float>](repeating: .zero, count: nv), Nn = P
    data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
      for i in 0..<nv {
        let o = base + i * 24
        P[i] = SIMD3(b.loadUnaligned(fromByteOffset: o, as: Float.self), b.loadUnaligned(fromByteOffset: o + 4, as: Float.self), b.loadUnaligned(fromByteOffset: o + 8, as: Float.self))
        Nn[i] = SIMD3(b.loadUnaligned(fromByteOffset: o + 12, as: Float.self), b.loadUnaligned(fromByteOffset: o + 16, as: Float.self), b.loadUnaligned(fromByteOffset: o + 20, as: Float.self))
      }
    }
    // sample for the search
    var sample = Array(0..<nv)
    sample.shuffle()
    sample = Array(sample.prefix(50_000))
    let thr: Float = 0.012, cosMin: Float = 0.85
    var planes: [(n: SIMD3<Float>, d: Float, kind: Int)] = [] // kind 1 floor, 2 wall, 3 flat top
    var free = sample
    let ys = P.map(\.y).sorted()
    let low = ys[ys.count / 10]
    for _ in 0..<12 {
      guard free.count > 2000 else { break }
      var bestN = SIMD3<Float>(0, 1, 0), bestD: Float = 0, bestCount = 0
      for _ in 0..<300 {
        let a = P[free[Int.random(in: 0..<free.count)]], b = P[free[Int.random(in: 0..<free.count)]], c = P[free[Int.random(in: 0..<free.count)]]
        var n = simd_cross(b - a, c - a)
        let l = simd_length(n)
        guard l > 1e-6 else { continue }
        n /= l
        let d = -simd_dot(n, a)
        var count = 0
        var j = 0
        while j < free.count { // every 4th point is enough to score
          let k = free[j]
          if abs(simd_dot(n, P[k]) + d) < thr && abs(simd_dot(n, Nn[k])) > cosMin { count += 1 }
          j += 4
        }
        if count > bestCount { bestCount = count; bestN = n; bestD = d }
      }
      let inl = free.filter { abs(simd_dot(bestN, P[$0]) + bestD) < thr && abs(simd_dot(bestN, Nn[$0])) > cosMin }
      guard inl.count >= sample.count / 50 else { break }
      // refine: average normal (same side) and offset
      var nsum = SIMD3<Float>.zero
      for k in inl { let nn = Nn[k]; nsum += simd_dot(nn, bestN) >= 0 ? nn : -nn }
      var n = simd_normalize(nsum)
      if simd_dot(n, bestN) < 0 { n = -n }
      var dsum: Float = 0
      for k in inl { dsum += -simd_dot(n, P[k]) }
      let d = dsum / Float(inl.count)
      let up = abs(n.y)
      var kind = 0
      if up < 0.2 { kind = 2 } else if up > 0.9 {
        let h = inl.map { P[$0].y }.sorted()[inl.count / 2]
        kind = h < low + 0.15 ? 1 : 3
      }
      if kind > 0 { planes.append((n, d, kind)) }
      let taken = Set(inl)
      free.removeAll { taken.contains($0) }
    }
    guard !planes.isEmpty else { return (0, 0, 0) }
    // snap the whole mesh (soft at the edge of the band so plane borders don't step)
    for i in 0..<nv {
      var best: (Float, Int) = (thr, -1)
      for (k, pl) in planes.enumerated() {
        let dist = abs(simd_dot(pl.n, P[i]) + pl.d)
        if dist < best.0 && abs(simd_dot(pl.n, Nn[i])) > cosMin { best = (dist, k) }
      }
      guard best.1 >= 0 else { continue }
      let pl = planes[best.1]
      let dist = simd_dot(pl.n, P[i]) + pl.d
      let f: Float = abs(dist) < 0.008 ? 1 : (thr - abs(dist)) / (thr - 0.008)
      P[i] -= pl.n * dist * f
      if f == 1 { Nn[i] = simd_dot(Nn[i], pl.n) >= 0 ? pl.n : -pl.n }
    }
    data.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
      for i in 0..<nv {
        let o = base + i * 24
        b.storeBytes(of: P[i].x, toByteOffset: o, as: Float.self); b.storeBytes(of: P[i].y, toByteOffset: o + 4, as: Float.self)
        b.storeBytes(of: P[i].z, toByteOffset: o + 8, as: Float.self)
        b.storeBytes(of: Nn[i].x, toByteOffset: o + 12, as: Float.self); b.storeBytes(of: Nn[i].y, toByteOffset: o + 16, as: Float.self)
        b.storeBytes(of: Nn[i].z, toByteOffset: o + 20, as: Float.self)
      }
    }
    try data.write(to: url, options: .atomic)
    return (planes.count, planes.filter { $0.kind == 1 }.count, planes.filter { $0.kind == 2 }.count)
  }
}

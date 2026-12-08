import ARKit
import SceneKit
import simd

/// On-phone depth fusion: every recorded LiDAR depth frame is folded into a 1.2 cm
/// truncated signed-distance grid (block-sparse), and marching cubes turns the changed
/// blocks into triangles while the scan runs. Finer than ARKit's own mesh (which is what
/// the coverage view draws) and the same method the office rebuild uses, so what is seen
/// on site is what the office gets. Everything runs on one background queue.
final class DepthFusion: @unchecked Sendable {
  static let voxel: Float = 0.012
  static let trunc: Float = 0.05 // wider band: fewer holes and less speckle on noisy (sunny, far) depth
  static let blockSize = 8
  static let maxWeight: Float = 48
  static let maxBlocks = 60_000           // ≈ 240 MB; a large pump room is ~25k

  final class Block {
    var tsdf = [Float](repeating: 1, count: 512)
    var weight = [Float](repeating: 0, count: 512)
    var dirty = false
    var vertices: [SIMD3<Float>] = []     // 3 per triangle, world space
    var normals: [SIMD3<Float>] = []
  }

  /// this instance's grid (the live scan uses the defaults; the AI sharpen pass uses finer voxels)
  let vox: Float
  let trc: Float
  let blockLimit: Int

  init(voxel: Float = DepthFusion.voxel, trunc: Float = DepthFusion.trunc, maxBlocks: Int = DepthFusion.maxBlocks) {
    vox = voxel; trc = trunc; blockLimit = maxBlocks
  }

  private var blocks: [Int64: Block] = [:]
  private var dirtyChunks = Set<Int64>()
  private let queue = DispatchQueue(label: "depth-fusion", qos: .userInitiated)
  private var pending = 0
  private let lock = NSLock()
  private var lastMeshBuild: CFTimeInterval = 0
  private(set) var frames = 0
  private(set) var triangles = 0
  private(set) var full = false
  /// Called on the main queue with a rebuilt chunk (38 cm cube): nil geometry = empty
  var onChunk: ((Int64, SCNGeometry?) -> Void)?
  var onStats: ((Int, Int, Bool) -> Void)?

  // MARK: keys

  @inline(__always) static func key(_ x: Int32, _ y: Int32, _ z: Int32) -> Int64 {
    (Int64(x &+ 0x100000) << 42) | (Int64(y &+ 0x100000) << 21) | Int64(z &+ 0x100000)
  }
  @inline(__always) static func unkey(_ k: Int64) -> (Int32, Int32, Int32) {
    (Int32((k >> 42) & 0x1FFFFF) - 0x100000, Int32((k >> 21) & 0x1FFFFF) - 0x100000, Int32(k & 0x1FFFFF) - 0x100000)
  }
  @inline(__always) static func floorDiv(_ a: Int32, _ b: Int32) -> Int32 { a >= 0 ? a / b : -((-a + b - 1) / b) }
  static func chunkKey(ofBlock bx: Int32, _ by: Int32, _ bz: Int32) -> Int64 { key(floorDiv(bx, 4), floorDiv(by, 4), floorDiv(bz, 4)) }

  // MARK: integrate

  /// Copies what it needs from the frame on the caller's thread, then fuses in the background.
  func integrate(_ frame: ARFrame) {
    lock.lock(); let busy = pending >= 2; if !busy { pending += 1 }; lock.unlock()
    guard !busy else { return }
    var started = false
    defer { if !started { lock.lock(); pending -= 1; lock.unlock() } }
    guard let depth = frame.sceneDepth, case .normal = frame.camera.trackingState else { return }
    let map = depth.depthMap
    let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
    CVPixelBufferLockBaseAddress(map, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else { return }
    let row = CVPixelBufferGetBytesPerRow(map) / MemoryLayout<Float32>.size
    let p = base.assumingMemoryBound(to: Float32.self)
    var d = [Float](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w { d[y * w + x] = p[y * row + x] } }
    var c = [UInt8](repeating: 2, count: w * h)
    if let cm = depth.confidenceMap {
      CVPixelBufferLockBaseAddress(cm, .readOnly)
      if let cb = CVPixelBufferGetBaseAddress(cm) {
        let crow = CVPixelBufferGetBytesPerRow(cm)
        let cp = cb.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { for x in 0..<w { c[y * w + x] = cp[y * crow + x] } }
      }
      CVPixelBufferUnlockBaseAddress(cm, .readOnly)
    }
    let scale = Float(w) / Float(frame.camera.imageResolution.width)
    var k = frame.camera.intrinsics
    k.columns.0.x *= scale; k.columns.1.y *= scale; k.columns.2.x *= scale; k.columns.2.y *= scale
    let pose = frame.camera.transform
    started = true
    queue.async { [self] in
      fuse(depth: d, conf: c, width: w, height: h, fx: k.columns.0.x, fy: k.columns.1.y, cx: k.columns.2.x, cy: k.columns.2.y, pose: pose)
      lock.lock(); pending -= 1; lock.unlock()
      let now = CACurrentMediaTime()
      if now - lastMeshBuild > 1.5 { lastMeshBuild = now; buildDirty() }
    }
  }

  private func block(_ k: Int64, create: Bool) -> Block? {
    if let b = blocks[k] { return b }
    guard create, !full else { return nil }
    if blocks.count >= blockLimit { full = true; return nil }
    let b = Block()
    blocks[k] = b
    return b
  }

  /// Fuses one depth map that is already in memory (saved LiDAR frames, AI photo depth), on the caller's thread
  /// via the fusion queue. `weight` scales how much it counts.
  func integrate(depth: [Float], conf: [UInt8]?, width: Int, height: Int, fx: Float, fy: Float, cx: Float, cy: Float,
                 pose: simd_float4x4, weight: Float = 1) {
    let c = conf ?? [UInt8](repeating: 2, count: width * height)
    queue.sync { fuse(depth: depth, conf: c, width: width, height: height, fx: fx, fy: fy, cx: cx, cy: cy, pose: pose, scale: weight) }
  }

  private func fuse(depth: [Float], conf: [UInt8], width w: Int, height h: Int, fx: Float, fy: Float, cx: Float, cy: Float, pose: simd_float4x4, scale: Float = 1) {
    let voxel = vox, inv = 1 / voxel, trunc = trc
    let r0 = simd_make_float3(pose.columns.0), r1 = simd_make_float3(pose.columns.1), r2 = simd_make_float3(pose.columns.2)
    let cam = simd_make_float3(pose.columns.3)
    let step = voxel * 0.75
    var lastKey: Int64 = .min
    var lastBlock: Block?
    let bs = Int32(Self.blockSize)
    @inline(__always) func update(_ p: SIMD3<Float>, sdf: Float, wgt: Float, carve: Bool) {
      let vx = Int32((p.x * inv).rounded(.down)), vy = Int32((p.y * inv).rounded(.down)), vz = Int32((p.z * inv).rounded(.down))
      let bk = Self.key(Self.floorDiv(vx, bs), Self.floorDiv(vy, bs), Self.floorDiv(vz, bs))
      let b: Block?
      if bk == lastKey { b = lastBlock } else { b = block(bk, create: !carve); lastKey = bk; lastBlock = b }
      guard let b else { return }
      let lx = Int(vx - Self.floorDiv(vx, bs) * bs), ly = Int(vy - Self.floorDiv(vy, bs) * bs), lz = Int(vz - Self.floorDiv(vz, bs) * bs)
      let i = (lx * 8 + ly) * 8 + lz
      let old = b.weight[i]
      if carve && old == 0 { return }
      let nw = min(old + wgt, Self.maxWeight)
      b.tsdf[i] = (b.tsdf[i] * old + max(-1, min(1, sdf / trunc)) * wgt) / nw
      b.weight[i] = nw
      b.dirty = true
    }
    for v in 0..<h {
      let yy = -(Float(v) - cy) / fy
      for u in 0..<w {
        let i = v * w + u
        let d = depth[i]
        guard d.isFinite, d > 0.25, d < 4.5, conf[i] >= 1 else { continue }
        let dc = SIMD3<Float>((Float(u) - cx) / fx, yy, -1)
        let dirw = r0 * dc.x + r1 * dc.y + r2 * dc.z
        let wgt: Float = (conf[i] >= 2 ? 1 : 0.5) * scale
        // the band around the surface
        var z = d - trunc
        while z <= d + trunc { update(cam + dirw * z, sdf: d - z, wgt: wgt, carve: false); z += step }
        // free space in front of it, coarsely, only where blocks already exist (kills floating noise)
        if u & 3 == 0, v & 3 == 0 {
          z = 0.3
          while z < d - trunc { update(cam + dirw * z, sdf: trunc, wgt: 0.25, carve: true); z += voxel * 2.5 }
        }
      }
    }
    frames += 1
    // a block's mesh also depends on the first layer of its +1 neighbours, so a change there
    // must rebuild the block on the -1 side too
    var touched: [Int64] = []
    for (k, b) in blocks where b.dirty { touched.append(k) }
    for k in touched {
      let (bx, by, bz) = Self.unkey(k)
      for dx: Int32 in -1...0 { for dy: Int32 in -1...0 { for dz: Int32 in -1...0 {
        if let n = blocks[Self.key(bx + dx, by + dy, bz + dz)] { n.dirty = true; dirtyChunks.insert(Self.chunkKey(ofBlock: bx + dx, by + dy, bz + dz)) }
      } } }
    }
  }

  // MARK: marching cubes

  private func sample(_ bx: Int32, _ by: Int32, _ bz: Int32, _ cache: inout [Int64: Block?]) -> ([Float], [Float]) {
    // 9×9×9 corner values for one block (its 8 cells per axis need the neighbour's first layer)
    var vals = [Float](repeating: 1, count: 729), wts = [Float](repeating: 0, count: 729)
    for ox: Int32 in 0..<2 { for oy: Int32 in 0..<2 { for oz: Int32 in 0..<2 {
      let k = Self.key(bx + ox, by + oy, bz + oz)
      let b: Block?
      if let c = cache[k] { b = c } else { b = blocks[k]; cache[k] = b }
      guard let b else { continue }
      let x0 = Int(ox) * 8, y0 = Int(oy) * 8, z0 = Int(oz) * 8
      let xs = ox == 0 ? 0..<8 : 0..<1, ys = oy == 0 ? 0..<8 : 0..<1, zs = oz == 0 ? 0..<8 : 0..<1
      for x in xs { for y in ys { for z in zs {
        let gi = ((x0 + x) * 9 + (y0 + y)) * 9 + (z0 + z)
        let li = (x * 8 + y) * 8 + z
        vals[gi] = b.tsdf[li]; wts[gi] = b.weight[li]
      } } }
    } } }
    return (vals, wts)
  }

  private func polygonize(_ bx: Int32, _ by: Int32, _ bz: Int32, _ cache: inout [Int64: Block?]) -> ([SIMD3<Float>], [SIMD3<Float>]) {
    let (vals, wts) = sample(bx, by, bz, &cache)
    var verts: [SIMD3<Float>] = [], norms: [SIMD3<Float>] = []
    let voxel = vox
    let origin = SIMD3<Float>(Float(bx), Float(by), Float(bz)) * (voxel * 8)
    @inline(__always) func at(_ x: Int, _ y: Int, _ z: Int) -> Int { (x * 9 + y) * 9 + z }
    let corner: [(Int, Int, Int)] = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)]
    let edgeC: [(Int, Int)] = [(0, 1), (1, 2), (2, 3), (3, 0), (4, 5), (5, 6), (6, 7), (7, 4), (0, 4), (1, 5), (2, 6), (3, 7)]
    var cv = [Float](repeating: 0, count: 8), cp = [SIMD3<Float>](repeating: .zero, count: 8)
    var ev = [SIMD3<Float>](repeating: .zero, count: 12)
    for x in 0..<8 { for y in 0..<8 { for z in 0..<8 {
      var index = 0, ok = true
      for i in 0..<8 {
        let (dx, dy, dz) = corner[i]
        let gi = at(x + dx, y + dy, z + dz)
        if wts[gi] < 1.5 { ok = false; break }
        cv[i] = vals[gi]
        cp[i] = origin + SIMD3<Float>(Float(x + dx), Float(y + dy), Float(z + dz)) * voxel
        if cv[i] < 0 { index |= 1 << i }
      }
      guard ok, index != 0, index != 255 else { continue }
      let edges = Int(Self.edgeTable[index])
      if edges == 0 { continue }
      for e in 0..<12 where edges & (1 << e) != 0 {
        let (a, b) = edgeC[e]
        let t = (0 - cv[a]) / (cv[b] - cv[a])
        ev[e] = cp[a] + (cp[b] - cp[a]) * max(0, min(1, t))
      }
      // gradient of the field at the cell: points from inside (negative) to outside
      var g = SIMD3<Float>.zero
      for i in 0..<8 { let (dx, dy, dz) = corner[i]; g += cv[i] * SIMD3<Float>(Float(dx) - 0.5, Float(dy) - 0.5, Float(dz) - 0.5) }
      let row = Self.triTable[index]
      var j = 0
      while j < 15, row[j] >= 0 {
        let p0 = ev[Int(row[j])]; var p1 = ev[Int(row[j + 1])], p2 = ev[Int(row[j + 2])]
        var n = simd_cross(p1 - p0, p2 - p0)
        let len = simd_length(n)
        j += 3
        if len < 1e-12 { continue }
        n /= len
        if simd_dot(n, g) < 0 { swap(&p1, &p2); n = -n }
        verts.append(p0); verts.append(p1); verts.append(p2)
        norms.append(n); norms.append(n); norms.append(n)
      }
    } } }
    return (verts, norms)
  }

  private func buildDirty() {
    guard !dirtyChunks.isEmpty else { return }
    let chunks = dirtyChunks
    dirtyChunks.removeAll()
    var cache: [Int64: Block?] = [:]
    var total = 0
    for ck in chunks {
      let (cx, cy, cz) = Self.unkey(ck)
      var cverts: [SIMD3<Float>] = [], cnorms: [SIMD3<Float>] = []
      for ox: Int32 in 0..<4 { for oy: Int32 in 0..<4 { for oz: Int32 in 0..<4 {
        let bx = cx * 4 + ox, by = cy * 4 + oy, bz = cz * 4 + oz
        guard let b = blocks[Self.key(bx, by, bz)] else { continue }
        if b.dirty { (b.vertices, b.normals) = polygonize(bx, by, bz, &cache); b.dirty = false }
        cverts.append(contentsOf: b.vertices); cnorms.append(contentsOf: b.normals)
      } } }
      let geometry: SCNGeometry? = cverts.isEmpty ? nil : Self.geometry(cverts, cnorms)
      DispatchQueue.main.async { self.onChunk?(ck, geometry) }
    }
    for b in blocks.values { total += b.vertices.count / 3 }
    triangles = total
    let f = frames, isFull = full
    DispatchQueue.main.async { self.onStats?(f, total, isFull) }
  }

  static func geometry(_ verts: [SIMD3<Float>], _ norms: [SIMD3<Float>]) -> SCNGeometry {
    let vs = SCNGeometrySource(vertices: verts.map { SCNVector3($0.x, $0.y, $0.z) })
    let ns = SCNGeometrySource(normals: norms.map { SCNVector3($0.x, $0.y, $0.z) })
    var idx = [UInt32](repeating: 0, count: verts.count)
    for i in 0..<verts.count { idx[i] = UInt32(i) }
    let el = SCNGeometryElement(indices: idx, primitiveType: .triangles)
    return SCNGeometry(sources: [vs, ns], elements: [el])
  }

  // MARK: export

  /// Binary PLY (x y z nx ny nz + faces), vertices shared along cube edges. Runs on the fusion queue.
  func exportPLY(to url: URL, completion: @escaping (Result<(vertices: Int, faces: Int), Error>) -> Void) {
    queue.async { [self] in
      buildDirty()
      var dict: [Int64: UInt32] = [:]
      var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], faces: [UInt32] = []
      let q: Float = 1 / (vox * 0.25)
      @inline(__always) func id(_ p: SIMD3<Float>, _ n: SIMD3<Float>) -> UInt32 {
        let x = Int32((p.x * q).rounded()), y = Int32((p.y * q).rounded()), z = Int32((p.z * q).rounded())
        let k = Self.key(x, y, z)
        if let i = dict[k] { normals[Int(i)] += n; return i }
        let i = UInt32(positions.count)
        dict[k] = i; positions.append(p); normals.append(n)
        return i
      }
      for b in blocks.values {
        var i = 0
        while i + 2 < b.vertices.count {
          let a = id(b.vertices[i], b.normals[i]), c = id(b.vertices[i + 1], b.normals[i + 1]), d = id(b.vertices[i + 2], b.normals[i + 2])
          if a != c, c != d, a != d { faces.append(a); faces.append(c); faces.append(d) }
          i += 3
        }
      }
      var header = "ply\nformat binary_little_endian 1.0\n"
      header += "comment Clarity Site fused \(vox < Self.voxel ? "LiDAR + AI photo depth" : "LiDAR") mesh (TSDF \(vox) m), ARKit world space (meters, +Y up)\n"
      header += "element vertex \(positions.count)\nproperty float x\nproperty float y\nproperty float z\nproperty float nx\nproperty float ny\nproperty float nz\n"
      header += "element face \(faces.count / 3)\nproperty list uchar uint vertex_indices\nend_header\n"
      var data = Data(header.utf8)
      data.reserveCapacity(data.count + positions.count * 24 + faces.count / 3 * 13)
      func put<T>(_ v: T) { withUnsafeBytes(of: v) { data.append(contentsOf: $0) } }
      for i in positions.indices {
        let p = positions[i]
        var n = normals[i]; let l = simd_length(n); n = l > 0 ? n / l : SIMD3<Float>(0, 1, 0)
        put(p.x); put(p.y); put(p.z); put(n.x); put(n.y); put(n.z)
      }
      var f = 0
      while f + 2 < faces.count { put(UInt8(3)); put(faces[f]); put(faces[f + 1]); put(faces[f + 2]); f += 3 }
      do { try data.write(to: url); let r = (positions.count, faces.count / 3); DispatchQueue.main.async { completion(.success(r)) } }
      catch { DispatchQueue.main.async { completion(.failure(error)) } }
    }
  }

  /// Low-memory export for after-the-scan meshes (fine mesh, Sharpen model): each block is meshed and
  /// written into the shared vertex list straight away (no triangle soup per block, no SceneKit copies),
  /// the TSDF blocks are freed before the file is written, and the file is streamed to disk in parts.
  /// The fusion can't be used again afterwards.
  func exportPLYAndRelease(to url: URL) throws -> (vertices: Int, faces: Int) {
    try queue.sync { [self] in
      var dict: [Int64: UInt32] = [:]
      var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], faces: [UInt32] = []
      let q: Float = 1 / (vox * 0.25)
      @inline(__always) func id(_ p: SIMD3<Float>, _ n: SIMD3<Float>) -> UInt32 {
        let x = Int32((p.x * q).rounded()), y = Int32((p.y * q).rounded()), z = Int32((p.z * q).rounded())
        let k = Self.key(x, y, z)
        if let i = dict[k] { normals[Int(i)] += n; return i }
        let i = UInt32(positions.count)
        dict[k] = i; positions.append(p); normals.append(n)
        return i
      }
      for k in Array(blocks.keys) {
        autoreleasepool {
          let (bx, by, bz) = Self.unkey(k)
          var cache: [Int64: Block?] = [:]
          let (vs, ns) = polygonize(bx, by, bz, &cache)
          var i = 0
          while i + 2 < vs.count {
            let a = id(vs[i], ns[i]), c = id(vs[i + 1], ns[i + 1]), d = id(vs[i + 2], ns[i + 2])
            if a != c, c != d, a != d { faces.append(a); faces.append(c); faces.append(d) }
            i += 3
          }
        }
      }
      // the TSDF is no longer needed: free it before writing
      dict = [:]
      blocks.removeAll(); dirtyChunks.removeAll(); full = true

      var header = "ply\nformat binary_little_endian 1.0\n"
      header += "comment Clarity Site fused \(vox < Self.voxel ? "LiDAR + AI photo depth" : "LiDAR") mesh (TSDF \(vox) m), ARKit world space (meters, +Y up)\n"
      header += "element vertex \(positions.count)\nproperty float x\nproperty float y\nproperty float z\nproperty float nx\nproperty float ny\nproperty float nz\n"
      header += "element face \(faces.count / 3)\nproperty list uchar uint vertex_indices\nend_header\n"
      FileManager.default.createFile(atPath: url.path, contents: Data(header.utf8))
      let h = try FileHandle(forWritingTo: url)
      defer { try? h.close() }
      try h.seekToEnd()
      var buf = Data(); buf.reserveCapacity(1 << 20)
      func put<T>(_ v: T) { withUnsafeBytes(of: v) { buf.append(contentsOf: $0) } }
      func flush(_ force: Bool = false) throws { if force || buf.count >= 1 << 20 { try h.write(contentsOf: buf); buf.removeAll(keepingCapacity: true) } }
      for i in positions.indices {
        let p = positions[i]
        var n = normals[i]; let l = simd_length(n); n = l > 0 ? n / l : SIMD3<Float>(0, 1, 0)
        put(p.x); put(p.y); put(p.z); put(n.x); put(n.y); put(n.z)
        try flush()
      }
      let nv = positions.count
      positions = []; normals = []
      var f = 0
      while f + 2 < faces.count { put(UInt8(3)); put(faces[f]); put(faces[f + 1]); put(faces[f + 2]); f += 3; try flush() }
      try flush(true)
      return (nv, faces.count / 3)
    }
  }

  func reset() {
    queue.async { [self] in
      blocks.removeAll(); dirtyChunks.removeAll(); frames = 0; triangles = 0; full = false
    }
  }

  // MARK: tables (Bourke / Lorensen & Cline)
  static let edgeTable: [UInt16] = [0,265,515,778,1030,1295,1541,1804,2060,2309,2575,2822,3082,3331,3593,3840,400,153,915,666,1430,1183,1941,1692,2460,2197,2975,2710,3482,3219,3993,3728,560,825,51,314,1590,1855,1077,1340,2620,2869,2111,2358,3642,3891,3129,3376,928,681,419,170,1958,1711,1445,1196,2988,2725,2479,2214,4010,3747,3497,3232,1120,1385,1635,1898,102,367,613,876,3180,3429,3695,3942,2154,2403,2665,2912,1520,1273,2035,1786,502,255,1013,764,3580,3317,4095,3830,2554,2291,3065,2800,1616,1881,1107,1370,598,863,85,348,3676,3925,3167,3414,2650,2899,2137,2384,1984,1737,1475,1226,966,719,453,204,4044,3781,3535,3270,3018,2755,2505,2240,2240,2505,2755,3018,3270,3535,3781,4044,204,453,719,966,1226,1475,1737,1984,2384,2137,2899,2650,3414,3167,3925,3676,348,85,863,598,1370,1107,1881,1616,2800,3065,2291,2554,3830,4095,3317,3580,764,1013,255,502,1786,2035,1273,1520,2912,2665,2403,2154,3942,3695,3429,3180,876,613,367,102,1898,1635,1385,1120,3232,3497,3747,4010,2214,2479,2725,2988,1196,1445,1711,1958,170,419,681,928,3376,3129,3891,3642,2358,2111,2869,2620,1340,1077,1855,1590,314,51,825,560,3728,3993,3219,3482,2710,2975,2197,2460,1692,1941,1183,1430,666,915,153,400,3840,3593,3331,3082,2822,2575,2309,2060,1804,1541,1295,1030,778,515,265,0]
  static let triTable: [[Int8]] = [[-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,8,3,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,1,9,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,8,3,9,8,1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,2,10,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,8,3,1,2,10,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[9,2,10,0,2,9,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[2,8,3,2,10,8,10,9,8,-1,-1,-1,-1,-1,-1,-1],[3,11,2,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,11,2,8,11,0,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,9,0,2,3,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,11,2,1,9,11,9,8,11,-1,-1,-1,-1,-1,-1,-1],[3,10,1,11,10,3,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,10,1,0,8,10,8,11,10,-1,-1,-1,-1,-1,-1,-1],[3,9,0,3,11,9,11,10,9,-1,-1,-1,-1,-1,-1,-1],[9,8,10,10,8,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,7,8,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,3,0,7,3,4,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,1,9,8,4,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,1,9,4,7,1,7,3,1,-1,-1,-1,-1,-1,-1,-1],[1,2,10,8,4,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[3,4,7,3,0,4,1,2,10,-1,-1,-1,-1,-1,-1,-1],[9,2,10,9,0,2,8,4,7,-1,-1,-1,-1,-1,-1,-1],[2,10,9,2,9,7,2,7,3,7,9,4,-1,-1,-1,-1],[8,4,7,3,11,2,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[11,4,7,11,2,4,2,0,4,-1,-1,-1,-1,-1,-1,-1],[9,0,1,8,4,7,2,3,11,-1,-1,-1,-1,-1,-1,-1],[4,7,11,9,4,11,9,11,2,9,2,1,-1,-1,-1,-1],[3,10,1,3,11,10,7,8,4,-1,-1,-1,-1,-1,-1,-1],[1,11,10,1,4,11,1,0,4,7,11,4,-1,-1,-1,-1],[4,7,8,9,0,11,9,11,10,11,0,3,-1,-1,-1,-1],[4,7,11,4,11,9,9,11,10,-1,-1,-1,-1,-1,-1,-1],[9,5,4,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[9,5,4,0,8,3,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,5,4,1,5,0,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[8,5,4,8,3,5,3,1,5,-1,-1,-1,-1,-1,-1,-1],[1,2,10,9,5,4,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[3,0,8,1,2,10,4,9,5,-1,-1,-1,-1,-1,-1,-1],[5,2,10,5,4,2,4,0,2,-1,-1,-1,-1,-1,-1,-1],[2,10,5,3,2,5,3,5,4,3,4,8,-1,-1,-1,-1],[9,5,4,2,3,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,11,2,0,8,11,4,9,5,-1,-1,-1,-1,-1,-1,-1],[0,5,4,0,1,5,2,3,11,-1,-1,-1,-1,-1,-1,-1],[2,1,5,2,5,8,2,8,11,4,8,5,-1,-1,-1,-1],[10,3,11,10,1,3,9,5,4,-1,-1,-1,-1,-1,-1,-1],[4,9,5,0,8,1,8,10,1,8,11,10,-1,-1,-1,-1],[5,4,0,5,0,11,5,11,10,11,0,3,-1,-1,-1,-1],[5,4,8,5,8,10,10,8,11,-1,-1,-1,-1,-1,-1,-1],[9,7,8,5,7,9,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[9,3,0,9,5,3,5,7,3,-1,-1,-1,-1,-1,-1,-1],[0,7,8,0,1,7,1,5,7,-1,-1,-1,-1,-1,-1,-1],[1,5,3,3,5,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[9,7,8,9,5,7,10,1,2,-1,-1,-1,-1,-1,-1,-1],[10,1,2,9,5,0,5,3,0,5,7,3,-1,-1,-1,-1],[8,0,2,8,2,5,8,5,7,10,5,2,-1,-1,-1,-1],[2,10,5,2,5,3,3,5,7,-1,-1,-1,-1,-1,-1,-1],[7,9,5,7,8,9,3,11,2,-1,-1,-1,-1,-1,-1,-1],[9,5,7,9,7,2,9,2,0,2,7,11,-1,-1,-1,-1],[2,3,11,0,1,8,1,7,8,1,5,7,-1,-1,-1,-1],[11,2,1,11,1,7,7,1,5,-1,-1,-1,-1,-1,-1,-1],[9,5,8,8,5,7,10,1,3,10,3,11,-1,-1,-1,-1],[5,7,0,5,0,9,7,11,0,1,0,10,11,10,0,-1],[11,10,0,11,0,3,10,5,0,8,0,7,5,7,0,-1],[11,10,5,7,11,5,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[10,6,5,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,8,3,5,10,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[9,0,1,5,10,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,8,3,1,9,8,5,10,6,-1,-1,-1,-1,-1,-1,-1],[1,6,5,2,6,1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,6,5,1,2,6,3,0,8,-1,-1,-1,-1,-1,-1,-1],[9,6,5,9,0,6,0,2,6,-1,-1,-1,-1,-1,-1,-1],[5,9,8,5,8,2,5,2,6,3,2,8,-1,-1,-1,-1],[2,3,11,10,6,5,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[11,0,8,11,2,0,10,6,5,-1,-1,-1,-1,-1,-1,-1],[0,1,9,2,3,11,5,10,6,-1,-1,-1,-1,-1,-1,-1],[5,10,6,1,9,2,9,11,2,9,8,11,-1,-1,-1,-1],[6,3,11,6,5,3,5,1,3,-1,-1,-1,-1,-1,-1,-1],[0,8,11,0,11,5,0,5,1,5,11,6,-1,-1,-1,-1],[3,11,6,0,3,6,0,6,5,0,5,9,-1,-1,-1,-1],[6,5,9,6,9,11,11,9,8,-1,-1,-1,-1,-1,-1,-1],[5,10,6,4,7,8,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,3,0,4,7,3,6,5,10,-1,-1,-1,-1,-1,-1,-1],[1,9,0,5,10,6,8,4,7,-1,-1,-1,-1,-1,-1,-1],[10,6,5,1,9,7,1,7,3,7,9,4,-1,-1,-1,-1],[6,1,2,6,5,1,4,7,8,-1,-1,-1,-1,-1,-1,-1],[1,2,5,5,2,6,3,0,4,3,4,7,-1,-1,-1,-1],[8,4,7,9,0,5,0,6,5,0,2,6,-1,-1,-1,-1],[7,3,9,7,9,4,3,2,9,5,9,6,2,6,9,-1],[3,11,2,7,8,4,10,6,5,-1,-1,-1,-1,-1,-1,-1],[5,10,6,4,7,2,4,2,0,2,7,11,-1,-1,-1,-1],[0,1,9,4,7,8,2,3,11,5,10,6,-1,-1,-1,-1],[9,2,1,9,11,2,9,4,11,7,11,4,5,10,6,-1],[8,4,7,3,11,5,3,5,1,5,11,6,-1,-1,-1,-1],[5,1,11,5,11,6,1,0,11,7,11,4,0,4,11,-1],[0,5,9,0,6,5,0,3,6,11,6,3,8,4,7,-1],[6,5,9,6,9,11,4,7,9,7,11,9,-1,-1,-1,-1],[10,4,9,6,4,10,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,10,6,4,9,10,0,8,3,-1,-1,-1,-1,-1,-1,-1],[10,0,1,10,6,0,6,4,0,-1,-1,-1,-1,-1,-1,-1],[8,3,1,8,1,6,8,6,4,6,1,10,-1,-1,-1,-1],[1,4,9,1,2,4,2,6,4,-1,-1,-1,-1,-1,-1,-1],[3,0,8,1,2,9,2,4,9,2,6,4,-1,-1,-1,-1],[0,2,4,4,2,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[8,3,2,8,2,4,4,2,6,-1,-1,-1,-1,-1,-1,-1],[10,4,9,10,6,4,11,2,3,-1,-1,-1,-1,-1,-1,-1],[0,8,2,2,8,11,4,9,10,4,10,6,-1,-1,-1,-1],[3,11,2,0,1,6,0,6,4,6,1,10,-1,-1,-1,-1],[6,4,1,6,1,10,4,8,1,2,1,11,8,11,1,-1],[9,6,4,9,3,6,9,1,3,11,6,3,-1,-1,-1,-1],[8,11,1,8,1,0,11,6,1,9,1,4,6,4,1,-1],[3,11,6,3,6,0,0,6,4,-1,-1,-1,-1,-1,-1,-1],[6,4,8,11,6,8,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[7,10,6,7,8,10,8,9,10,-1,-1,-1,-1,-1,-1,-1],[0,7,3,0,10,7,0,9,10,6,7,10,-1,-1,-1,-1],[10,6,7,1,10,7,1,7,8,1,8,0,-1,-1,-1,-1],[10,6,7,10,7,1,1,7,3,-1,-1,-1,-1,-1,-1,-1],[1,2,6,1,6,8,1,8,9,8,6,7,-1,-1,-1,-1],[2,6,9,2,9,1,6,7,9,0,9,3,7,3,9,-1],[7,8,0,7,0,6,6,0,2,-1,-1,-1,-1,-1,-1,-1],[7,3,2,6,7,2,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[2,3,11,10,6,8,10,8,9,8,6,7,-1,-1,-1,-1],[2,0,7,2,7,11,0,9,7,6,7,10,9,10,7,-1],[1,8,0,1,7,8,1,10,7,6,7,10,2,3,11,-1],[11,2,1,11,1,7,10,6,1,6,7,1,-1,-1,-1,-1],[8,9,6,8,6,7,9,1,6,11,6,3,1,3,6,-1],[0,9,1,11,6,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[7,8,0,7,0,6,3,11,0,11,6,0,-1,-1,-1,-1],[7,11,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[7,6,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[3,0,8,11,7,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,1,9,11,7,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[8,1,9,8,3,1,11,7,6,-1,-1,-1,-1,-1,-1,-1],[10,1,2,6,11,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,2,10,3,0,8,6,11,7,-1,-1,-1,-1,-1,-1,-1],[2,9,0,2,10,9,6,11,7,-1,-1,-1,-1,-1,-1,-1],[6,11,7,2,10,3,10,8,3,10,9,8,-1,-1,-1,-1],[7,2,3,6,2,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[7,0,8,7,6,0,6,2,0,-1,-1,-1,-1,-1,-1,-1],[2,7,6,2,3,7,0,1,9,-1,-1,-1,-1,-1,-1,-1],[1,6,2,1,8,6,1,9,8,8,7,6,-1,-1,-1,-1],[10,7,6,10,1,7,1,3,7,-1,-1,-1,-1,-1,-1,-1],[10,7,6,1,7,10,1,8,7,1,0,8,-1,-1,-1,-1],[0,3,7,0,7,10,0,10,9,6,10,7,-1,-1,-1,-1],[7,6,10,7,10,8,8,10,9,-1,-1,-1,-1,-1,-1,-1],[6,8,4,11,8,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[3,6,11,3,0,6,0,4,6,-1,-1,-1,-1,-1,-1,-1],[8,6,11,8,4,6,9,0,1,-1,-1,-1,-1,-1,-1,-1],[9,4,6,9,6,3,9,3,1,11,3,6,-1,-1,-1,-1],[6,8,4,6,11,8,2,10,1,-1,-1,-1,-1,-1,-1,-1],[1,2,10,3,0,11,0,6,11,0,4,6,-1,-1,-1,-1],[4,11,8,4,6,11,0,2,9,2,10,9,-1,-1,-1,-1],[10,9,3,10,3,2,9,4,3,11,3,6,4,6,3,-1],[8,2,3,8,4,2,4,6,2,-1,-1,-1,-1,-1,-1,-1],[0,4,2,4,6,2,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,9,0,2,3,4,2,4,6,4,3,8,-1,-1,-1,-1],[1,9,4,1,4,2,2,4,6,-1,-1,-1,-1,-1,-1,-1],[8,1,3,8,6,1,8,4,6,6,10,1,-1,-1,-1,-1],[10,1,0,10,0,6,6,0,4,-1,-1,-1,-1,-1,-1,-1],[4,6,3,4,3,8,6,10,3,0,3,9,10,9,3,-1],[10,9,4,6,10,4,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,9,5,7,6,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,8,3,4,9,5,11,7,6,-1,-1,-1,-1,-1,-1,-1],[5,0,1,5,4,0,7,6,11,-1,-1,-1,-1,-1,-1,-1],[11,7,6,8,3,4,3,5,4,3,1,5,-1,-1,-1,-1],[9,5,4,10,1,2,7,6,11,-1,-1,-1,-1,-1,-1,-1],[6,11,7,1,2,10,0,8,3,4,9,5,-1,-1,-1,-1],[7,6,11,5,4,10,4,2,10,4,0,2,-1,-1,-1,-1],[3,4,8,3,5,4,3,2,5,10,5,2,11,7,6,-1],[7,2,3,7,6,2,5,4,9,-1,-1,-1,-1,-1,-1,-1],[9,5,4,0,8,6,0,6,2,6,8,7,-1,-1,-1,-1],[3,6,2,3,7,6,1,5,0,5,4,0,-1,-1,-1,-1],[6,2,8,6,8,7,2,1,8,4,8,5,1,5,8,-1],[9,5,4,10,1,6,1,7,6,1,3,7,-1,-1,-1,-1],[1,6,10,1,7,6,1,0,7,8,7,0,9,5,4,-1],[4,0,10,4,10,5,0,3,10,6,10,7,3,7,10,-1],[7,6,10,7,10,8,5,4,10,4,8,10,-1,-1,-1,-1],[6,9,5,6,11,9,11,8,9,-1,-1,-1,-1,-1,-1,-1],[3,6,11,0,6,3,0,5,6,0,9,5,-1,-1,-1,-1],[0,11,8,0,5,11,0,1,5,5,6,11,-1,-1,-1,-1],[6,11,3,6,3,5,5,3,1,-1,-1,-1,-1,-1,-1,-1],[1,2,10,9,5,11,9,11,8,11,5,6,-1,-1,-1,-1],[0,11,3,0,6,11,0,9,6,5,6,9,1,2,10,-1],[11,8,5,11,5,6,8,0,5,10,5,2,0,2,5,-1],[6,11,3,6,3,5,2,10,3,10,5,3,-1,-1,-1,-1],[5,8,9,5,2,8,5,6,2,3,8,2,-1,-1,-1,-1],[9,5,6,9,6,0,0,6,2,-1,-1,-1,-1,-1,-1,-1],[1,5,8,1,8,0,5,6,8,3,8,2,6,2,8,-1],[1,5,6,2,1,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,3,6,1,6,10,3,8,6,5,6,9,8,9,6,-1],[10,1,0,10,0,6,9,5,0,5,6,0,-1,-1,-1,-1],[0,3,8,5,6,10,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[10,5,6,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[11,5,10,7,5,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[11,5,10,11,7,5,8,3,0,-1,-1,-1,-1,-1,-1,-1],[5,11,7,5,10,11,1,9,0,-1,-1,-1,-1,-1,-1,-1],[10,7,5,10,11,7,9,8,1,8,3,1,-1,-1,-1,-1],[11,1,2,11,7,1,7,5,1,-1,-1,-1,-1,-1,-1,-1],[0,8,3,1,2,7,1,7,5,7,2,11,-1,-1,-1,-1],[9,7,5,9,2,7,9,0,2,2,11,7,-1,-1,-1,-1],[7,5,2,7,2,11,5,9,2,3,2,8,9,8,2,-1],[2,5,10,2,3,5,3,7,5,-1,-1,-1,-1,-1,-1,-1],[8,2,0,8,5,2,8,7,5,10,2,5,-1,-1,-1,-1],[9,0,1,5,10,3,5,3,7,3,10,2,-1,-1,-1,-1],[9,8,2,9,2,1,8,7,2,10,2,5,7,5,2,-1],[1,3,5,3,7,5,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,8,7,0,7,1,1,7,5,-1,-1,-1,-1,-1,-1,-1],[9,0,3,9,3,5,5,3,7,-1,-1,-1,-1,-1,-1,-1],[9,8,7,5,9,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[5,8,4,5,10,8,10,11,8,-1,-1,-1,-1,-1,-1,-1],[5,0,4,5,11,0,5,10,11,11,3,0,-1,-1,-1,-1],[0,1,9,8,4,10,8,10,11,10,4,5,-1,-1,-1,-1],[10,11,4,10,4,5,11,3,4,9,4,1,3,1,4,-1],[2,5,1,2,8,5,2,11,8,4,5,8,-1,-1,-1,-1],[0,4,11,0,11,3,4,5,11,2,11,1,5,1,11,-1],[0,2,5,0,5,9,2,11,5,4,5,8,11,8,5,-1],[9,4,5,2,11,3,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[2,5,10,3,5,2,3,4,5,3,8,4,-1,-1,-1,-1],[5,10,2,5,2,4,4,2,0,-1,-1,-1,-1,-1,-1,-1],[3,10,2,3,5,10,3,8,5,4,5,8,0,1,9,-1],[5,10,2,5,2,4,1,9,2,9,4,2,-1,-1,-1,-1],[8,4,5,8,5,3,3,5,1,-1,-1,-1,-1,-1,-1,-1],[0,4,5,1,0,5,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[8,4,5,8,5,3,9,0,5,0,3,5,-1,-1,-1,-1],[9,4,5,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,11,7,4,9,11,9,10,11,-1,-1,-1,-1,-1,-1,-1],[0,8,3,4,9,7,9,11,7,9,10,11,-1,-1,-1,-1],[1,10,11,1,11,4,1,4,0,7,4,11,-1,-1,-1,-1],[3,1,4,3,4,8,1,10,4,7,4,11,10,11,4,-1],[4,11,7,9,11,4,9,2,11,9,1,2,-1,-1,-1,-1],[9,7,4,9,11,7,9,1,11,2,11,1,0,8,3,-1],[11,7,4,11,4,2,2,4,0,-1,-1,-1,-1,-1,-1,-1],[11,7,4,11,4,2,8,3,4,3,2,4,-1,-1,-1,-1],[2,9,10,2,7,9,2,3,7,7,4,9,-1,-1,-1,-1],[9,10,7,9,7,4,10,2,7,8,7,0,2,0,7,-1],[3,7,10,3,10,2,7,4,10,1,10,0,4,0,10,-1],[1,10,2,8,7,4,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,9,1,4,1,7,7,1,3,-1,-1,-1,-1,-1,-1,-1],[4,9,1,4,1,7,0,8,1,8,7,1,-1,-1,-1,-1],[4,0,3,7,4,3,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[4,8,7,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[9,10,8,10,11,8,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[3,0,9,3,9,11,11,9,10,-1,-1,-1,-1,-1,-1,-1],[0,1,10,0,10,8,8,10,11,-1,-1,-1,-1,-1,-1,-1],[3,1,10,11,3,10,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,2,11,1,11,9,9,11,8,-1,-1,-1,-1,-1,-1,-1],[3,0,9,3,9,11,1,2,9,2,11,9,-1,-1,-1,-1],[0,2,11,8,0,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[3,2,11,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[2,3,8,2,8,10,10,8,9,-1,-1,-1,-1,-1,-1,-1],[9,10,2,0,9,2,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[2,3,8,2,8,10,0,1,8,1,10,8,-1,-1,-1,-1],[1,10,2,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[1,3,8,9,1,8,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,9,1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[0,3,8,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1],[-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1]]
}

import ARKit
import simd

/// Pipe outside diameter from ONE view, so it works on a horizontal pipe whose back you can't see.
///
/// 1. Axis direction: LiDAR surface normals around the crosshair are all perpendicular to the pipe
///    axis, so the axis is the direction with the least normal energy (smallest eigenvector of Σ n·nᵀ).
/// 2. Silhouette: across the pipe (perpendicular to the axis as seen in the photo) the depth jumps
///    where the pipe ends and the background starts; the full-resolution photo pins that edge to the pixel.
/// 3. The two edge rays are tangents of the pipe. With α the angle between them (measured in the plane
///    perpendicular to the axis) and d the LiDAR distance to the front of the pipe along the bisector:
///       r = d · sin(α/2) / (1 − sin(α/2))
///    The front of the pipe faces the camera, which is where LiDAR is most accurate, and the edges come
///    from the photo, so LiDAR's softening of curved surfaces (which made a full-circle fit read DN150
///    galvanised as 157 mm) does not enter.
/// Tested on the 3 Dec pipe scan (DN150 galvanised, vertical): 797 views, median 168 mm, middle half 166–171.
enum PipeGauge {
  struct Result {
    var od: Float            // mm
    var spread: Float        // mm, std of the per-line readings
    var lines: Int
    var axis: SIMD3<Float>   // world, unit
    var front: SIMD3<Float>  // world point on the front of the pipe at the crosshair
  }

  enum Failure: Error, CustomStringConvertible {
    case noDepth, noSurface, notRound, noEdges
    var description: String {
      switch self {
      case .noDepth: "No LiDAR depth in this frame. Hold still a moment and try again."
      case .noSurface: "The crosshair isn't on the pipe. Aim at the middle of the pipe, 0.4–1.2 m away."
      case .notRound: "That surface looks flat, not round. Aim at the middle of the pipe."
      case .noEdges: "Couldn't see both sides of the pipe. Step back so the whole pipe width is on screen with some background beside it."
      }
    }
  }

  static func measure(frame: ARFrame, at worldPoint: SIMD3<Float>) -> Result? {
    try? measureOrThrow(frame: frame, at: worldPoint)
  }

  static func measureOrThrow(frame: ARFrame, at worldPoint: SIMD3<Float>) throws -> Result {
    guard let sd = frame.sceneDepth else { throw Failure.noDepth }
    let depthMap = sd.depthMap
    let dw = CVPixelBufferGetWidth(depthMap), dh = CVPixelBufferGetHeight(depthMap)
    CVPixelBufferLockBaseAddress(depthMap, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
    guard let dBase = CVPixelBufferGetBaseAddress(depthMap) else { throw Failure.noDepth }
    let dRow = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.size
    let dp = dBase.assumingMemoryBound(to: Float32.self)
    var conf: UnsafePointer<UInt8>?
    var cRow = 0
    if let cm = sd.confidenceMap {
      CVPixelBufferLockBaseAddress(cm, .readOnly)
      if let cb = CVPixelBufferGetBaseAddress(cm) { conf = UnsafePointer(cb.assumingMemoryBound(to: UInt8.self)); cRow = CVPixelBufferGetBytesPerRow(cm) }
    }
    defer { if let cm = sd.confidenceMap { CVPixelBufferUnlockBaseAddress(cm, .readOnly) } }

    // full-resolution luma (plane 0 of the YCbCr camera image)
    let img = frame.capturedImage
    CVPixelBufferLockBaseAddress(img, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(img, .readOnly) }
    guard CVPixelBufferGetPlaneCount(img) >= 1, let yBase = CVPixelBufferGetBaseAddressOfPlane(img, 0) else { throw Failure.noDepth }
    let iw = CVPixelBufferGetWidthOfPlane(img, 0), ih = CVPixelBufferGetHeightOfPlane(img, 0)
    let yRow = CVPixelBufferGetBytesPerRowOfPlane(img, 0)
    let yp = yBase.assumingMemoryBound(to: UInt8.self)

    let K = frame.camera.intrinsics
    let fx = K.columns.0.x, fy = K.columns.1.y, cx = K.columns.2.x, cy = K.columns.2.y
    let sx = Float(dw) / Float(iw), sy = Float(dh) / Float(ih)
    let camToWorld = frame.camera.transform
    let worldToCam = camToWorld.inverse

    @inline(__always) func depthAt(_ u: Int, _ v: Int) -> Float {
      guard u >= 0, v >= 0, u < dw, v < dh else { return .nan }
      return dp[v * dRow + u]
    }
    @inline(__always) func depthBilinear(_ x: Float, _ y: Float) -> Float {
      let x0 = Int(floor(x)), y0 = Int(floor(y)); let tx = x - Float(x0), ty = y - Float(y0)
      let a = depthAt(x0, y0), b = depthAt(x0 + 1, y0), c = depthAt(x0, y0 + 1), d = depthAt(x0 + 1, y0 + 1)
      if !(a.isFinite && b.isFinite && c.isFinite && d.isFinite) { return depthAt(Int(x.rounded()), Int(y.rounded())) }
      return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
    }
    @inline(__always) func confAt(_ u: Int, _ v: Int) -> UInt8 {
      guard let conf, u >= 0, v >= 0, u < dw, v < dh else { return 2 }
      return conf[v * cRow + u]
    }
    @inline(__always) func luma(_ x: Float, _ y: Float) -> Float {
      let x0 = Int(floor(x)), y0 = Int(floor(y))
      guard x0 >= 0, y0 >= 0, x0 + 1 < iw, y0 + 1 < ih else { return .nan }
      let tx = x - Float(x0), ty = y - Float(y0)
      let a = Float(yp[y0 * yRow + x0]), b = Float(yp[y0 * yRow + x0 + 1])
      let c = Float(yp[(y0 + 1) * yRow + x0]), d = Float(yp[(y0 + 1) * yRow + x0 + 1])
      return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
    }
    // camera frame: x right, y up, z towards the viewer (ARKit)
    @inline(__always) func camPoint(du: Int, dv: Int) -> SIMD3<Float>? {
      let z = depthAt(du, dv)
      guard z.isFinite, z > 0.1 else { return nil }
      let u = (Float(du) + 0.5) / sx, v = (Float(dv) + 0.5) / sy
      return SIMD3((u - cx) / fx * z, -(v - cy) / fy * z, -z)
    }
    @inline(__always) func toImage(_ p: SIMD3<Float>) -> SIMD2<Float> {
      SIMD2(fx * p.x / -p.z + cx, fy * -p.y / -p.z + cy)
    }
    @inline(__always) func ray(_ px: SIMD2<Float>) -> SIMD3<Float> {
      simd_normalize(SIMD3((px.x - cx) / fx, -(px.y - cy) / fy, -1))
    }

    // crosshair point in camera space and in depth pixels
    let pc4 = worldToCam * SIMD4(worldPoint, 1)
    let pc = SIMD3(pc4.x, pc4.y, pc4.z)
    guard pc.z < -0.15 else { throw Failure.noSurface }
    let pImg = toImage(pc)
    let u0 = Int(pImg.x * sx), v0 = Int(pImg.y * sy)
    let d0 = depthAt(u0, v0)
    guard d0.isFinite, d0 > 0.15, d0 < 2.5 else { throw Failure.noSurface }

    // 1. axis from normals
    var M = simd_float3x3(0)
    var count = 0
    let w = 12
    for v in max(0, v0 - w)..<min(dh - 1, v0 + w) {
      for u in max(0, u0 - w)..<min(dw - 1, u0 + w) {
        guard confAt(u, v) >= 2, abs(depthAt(u, v) - d0) < 0.06,
              let p = camPoint(du: u, dv: v), let pu = camPoint(du: u + 1, dv: v), let pv = camPoint(du: u, dv: v + 1) else { continue }
        var n = simd_cross(pu - p, pv - p)
        let l = simd_length(n)
        guard l > 1e-9 else { continue }
        n /= l
        M = M + simd_float3x3(rows: [n * n.x, n * n.y, n * n.z])
        count += 1
      }
    }
    guard count >= 40 else { throw Failure.noSurface }
    // smallest eigenvector of M = largest of (trace·I − M): power iteration
    let tr = M.columns.0.x + M.columns.1.y + M.columns.2.z
    let A = simd_float3x3(diagonal: SIMD3(repeating: tr)) - M
    var axis = simd_normalize(SIMD3<Float>(0.31, 0.83, 0.47))
    for _ in 0..<60 { axis = simd_normalize(A * axis) }
    // a cylinder has one direction with almost no normal energy; a flat wall has two
    let e = (M * axis)
    let lamMin = simd_dot(axis, e), lamSum = tr
    guard lamMin / max(lamSum, 1e-6) < 0.08 else { throw Failure.notRound }

    // 2. silhouette lines
    var aImg = toImage(pc + axis * 0.05) - pImg
    guard simd_length(aImg) > 1 else { throw Failure.notRound } // looking straight down the pipe
    aImg = simd_normalize(aImg)
    let perp = SIMD2(-aImg.y, aImg.x)
    func flat(_ r: SIMD3<Float>) -> SIMD3<Float> { simd_normalize(r - simd_dot(r, axis) * axis) }

    let half = 600                                   // ± full-res pixels searched across
    var readings: [Float] = []
    for s in stride(from: Float(-60), through: 60, by: 10) {
      let base = pImg + aImg * s
      var dep = [Float](repeating: .nan, count: 2 * half + 1)
      var lum = [Float](repeating: .nan, count: 2 * half + 1)
      for i in 0...(2 * half) {
        let q = base + perp * Float(i - half)
        guard q.x >= 1, q.y >= 1, q.x < Float(iw - 2), q.y < Float(ih - 2) else { continue }
        dep[i] = depthAt(Int(q.x * sx), Int(q.y * sy))
        lum[i] = luma(q.x, q.y)
      }
      let mid = half
      let dmid = dep[mid]
      guard dmid.isFinite else { continue }
      func edge(_ dir: Int) -> Int? {
        var i = mid, prev = dmid
        while i + dir > 0, i + dir < 2 * half {
          i += dir
          let v = dep[i]
          guard v.isFinite else { return nil }
          if v - prev > 0.025 || v - dmid > 0.25 { return i }
          prev = v
        }
        return nil
      }
      guard let e1 = edge(-1), let e2 = edge(1) else { continue }
      // photo edge within ±21 px of the depth edge: strongest gradient of the smoothed profile
      func refine(_ e: Int) -> Int? {
        var best = -1, bestG: Float = 0
        for i in max(3, e - 21)...min(2 * half - 3, e + 21) {
          let a = (lum[i + 1] + lum[i + 2] + lum[i + 3]) / 3, b = (lum[i - 1] + lum[i - 2] + lum[i - 3]) / 3
          guard a.isFinite, b.isFinite else { continue }
          let g = abs(a - b)
          if g > bestG { bestG = g; best = i }
        }
        return best >= 0 && bestG > 6 ? best : nil
      }
      guard let i1 = refine(e1), let i2 = refine(e2) else { continue }
      let q1 = base + perp * Float(i1 - half), q2 = base + perp * Float(i2 - half)
      let r1 = flat(ray(q1)), r2 = flat(ray(q2))
      let alpha = acos(max(-1, min(1, simd_dot(r1, r2))))
      let sa = sin(alpha / 2)
      guard sa > 0.005, sa < 0.6 else { continue }
      let bp = (q1 + q2) / 2
      let dd = depthBilinear(bp.x * sx - 0.5, bp.y * sy - 0.5)
      guard dd.isFinite, dd > 0.1 else { continue }
      let rb = ray(bp)
      let pf = rb * (dd / abs(rb.z))
      let dFront = simd_length(pf - simd_dot(pf, axis) * axis)
      readings.append(2 * dFront * sa / (1 - sa) * 1000)
    }
    guard readings.count >= 3 else { throw Failure.noEdges }
    readings.sort()
    let med = readings[readings.count / 2]
    let kept = readings.filter { abs($0 - med) < 0.08 * med }
    guard kept.count >= 3 else { throw Failure.noEdges }
    let od = kept[kept.count / 2]
    let mean = kept.reduce(0, +) / Float(kept.count)
    let spread = sqrt(kept.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(kept.count))
    let axisWorld = simd_normalize(SIMD3(camToWorld.columns.0.x, camToWorld.columns.0.y, camToWorld.columns.0.z) * axis.x
                                   + SIMD3(camToWorld.columns.1.x, camToWorld.columns.1.y, camToWorld.columns.1.z) * axis.y
                                   + SIMD3(camToWorld.columns.2.x, camToWorld.columns.2.y, camToWorld.columns.2.z) * axis.z)
    return Result(od: od, spread: spread, lines: kept.count, axis: axisWorld, front: worldPoint)
  }

  /// "OD 168 mm → DN150 (steel 168.3)" for the note text and the live label
  static func describe(_ r: Result) -> String {
    let od = Double(r.od)
    var s = String(format: "Pipe OD %.0f mm (±%.0f)", od, max(1, r.spread))
    if let m = PipeSizes.suggest(od: od) {
      s += String(format: " → DN%ld (%@ %.1f)", m.dn, material(od: m.matched), m.matched)
    } else {
      s += " – no standard size within 6 %, check with a tape"
    }
    let vertical = abs(r.axis.y) > 0.9, level = abs(r.axis.y) < 0.1
    s += vertical ? ", vertical" : (level ? ", horizontal" : String(format: ", %.0f° from level", asin(min(1, abs(r.axis.y))) * 180 / .pi))
    return s
  }

  static func material(od: Double) -> String {
    let steel: Set<Double> = [33.7, 42.4, 48.3, 60.3, 76.1, 88.9, 114.3, 139.7, 168.3, 219.1, 273.0, 323.9, 355.6, 406.4, 457.0, 508.0]
    let pvc: Set<Double> = [32, 40, 50, 63, 75, 90, 110, 125, 160, 200, 225, 250, 315, 355, 400, 450, 500]
    return steel.contains(od) ? "steel" : (pvc.contains(od) ? "PVC/HDPE" : "ductile iron")
  }
}

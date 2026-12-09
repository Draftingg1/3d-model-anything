import ARKit
import AVFoundation
import CoreLocation
import os
import SceneKit
import SwiftUI
import UIKit

// Clarity Site: walk video with tracking.
// The walk-around video is recorded through ARKit instead of the plain camera, so every moment of
// the video knows where the phone was, which way it looked and what the LiDAR hit in the middle of
// the screen. World axes are aligned to gravity and compass heading: x = east, -z = north, y = up.
// Saved next to the video as site/videos/<id>.walk.json. Used for:
//  • the site plan (walking path, outline points of walls/fences/tanks, names pinned where you
//    pointed when you said them), exported as PDF and DXF;
//  • the office render (camera pose + intrinsics per sample, so video frames can be used with COLMAP).

struct WalkSample: Codable {
  /// seconds into the video
  var t: Double
  /// camera position (world metres)
  var p: [Float]
  /// unit vector the camera looks along (world)
  var look: [Float]
  /// where the LiDAR hit the middle of the screen (world metres)
  var hit: [Float]?
  /// hits across the screen (left to right), for outlines of walls, fences and tanks
  var side: [[Float]]?
  /// full camera-to-world transform, column-major (for the office render)
  var cam: [Float]?
}

struct WalkTrackFile: Codable {
  var format = "clarity-walk/1"
  var startedAt = Date()
  /// true when ARKit aligned the world to compass heading (x east, -z north)
  var headingAligned = true
  var latitude: Double?
  var longitude: Double?
  var accuracy: Double?
  /// camera intrinsics of the video (column-major 3x3) and the recorded image size (sensor landscape)
  var intrinsics: [Float]?
  var width = 0
  var height = 0
  var samples: [WalkSample] = []

  static func load(_ url: URL) -> WalkTrackFile? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return try? d.decode(WalkTrackFile.self, from: data)
  }

  func write(to url: URL) throws {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    try e.encode(self).write(to: url, options: .atomic)
  }
}

// MARK: - Recorder

final class WalkRecorder: NSObject, ObservableObject, ARSessionDelegate, CLLocationManagerDelegate {
  let session = ARSession()
  @Published var seconds: Double = 0
  @Published var metres: Double = 0
  @Published var status = "Starting…"
  @Published var tracking = false
  @Published var recording = false
  @Published var memoryPercent = 0

  private let queue = DispatchQueue(label: "clarity.walk")
  private var writer: AVAssetWriter?
  private var input: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var audio: AVAudioRecorder?
  private var firstTime: Double?
  private var lastFrameTime = -1.0
  private var lastSample = -1.0
  private var lastPos: SIMD3<Float>?
  private var track = WalkTrackFile()
  private let location = CLLocationManager()
  private(set) var videoURL: URL
  private(set) var audioURL: URL

  override init() {
    let tmp = FileManager.default.temporaryDirectory
    videoURL = tmp.appendingPathComponent("walk-\(UUID().uuidString).mov")
    audioURL = tmp.appendingPathComponent("walk-\(UUID().uuidString).m4a")
    super.init()
    session.delegate = self
    session.delegateQueue = queue
    location.delegate = self
    location.desiredAccuracy = kCLLocationAccuracyBest
  }

  /// build 41: nil = no zone map to line up with; false = still finding the scans; true = lined up
  @Published var linedUp: Bool?
  private var usesMap = false

  func start(worldMap: ARWorldMap? = nil) {
    let c = ARWorldTrackingConfiguration()
    if let worldMap {
      // line the walk up with the zone's scans (same frame as Continue), so labels land on scanned things
      c.worldAlignment = .gravity
      c.initialWorldMap = worldMap
      usesMap = true
      linedUp = false
    } else {
      c.worldAlignment = .gravityAndHeading
    }
    c.planeDetection = [.horizontal, .vertical]
    if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics.insert(.sceneDepth) }
    session.run(c, options: [.resetTracking, .removeExistingAnchors])
    location.requestWhenInUseAuthorization()
    location.requestLocation()
  }

  func beginRecording() {
    do {
      let s = AVAudioSession.sharedInstance()
      try s.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
      try s.setActive(true)
      let a = try AVAudioRecorder(url: audioURL, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                                                          AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue])
      a.record()
      audio = a
    } catch {
      DispatchQueue.main.async { self.status = "Sound not recorded: \(error.localizedDescription)" }
    }
    queue.async {
      self.firstTime = nil
      self.track = WalkTrackFile()
      self.track.startedAt = Date()
      self.track.headingAligned = !self.usesMap
      DispatchQueue.main.async { self.recording = true }
    }
  }

  /// stops and returns the merged video (picture + sound) and the track
  func finish() async -> (URL, WalkTrackFile)? {
    let (writer, input, track) = await withCheckedContinuation { (c: CheckedContinuation<(AVAssetWriter?, AVAssetWriterInput?, WalkTrackFile), Never>) in
      queue.async {
        let w = self.writer, i = self.input, t = self.track
        self.writer = nil; self.input = nil; self.adaptor = nil
        DispatchQueue.main.async { self.recording = false }
        c.resume(returning: (w, i, t))
      }
    }
    audio?.stop()
    session.pause()
    guard let writer, let input, writer.status == .writing else { return nil }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { return nil }
    let merged = FileManager.default.temporaryDirectory.appendingPathComponent("walk-\(UUID().uuidString)-merged.mov")
    if await Self.merge(video: videoURL, audio: audioURL, to: merged) {
      try? FileManager.default.removeItem(at: videoURL)
      try? FileManager.default.removeItem(at: audioURL)
      return (merged, track)
    }
    return (videoURL, track)
  }

  func cancel() {
    audio?.stop()
    session.pause()
    queue.async {
      self.input?.markAsFinished()
      self.writer?.cancelWriting()
      self.writer = nil; self.input = nil; self.adaptor = nil
    }
    try? FileManager.default.removeItem(at: audioURL)
  }

  private static func merge(video: URL, audio: URL, to out: URL) async -> Bool {
    let v = AVURLAsset(url: video), a = AVURLAsset(url: audio)
    let comp = AVMutableComposition()
    do {
      guard let vt = try await v.loadTracks(withMediaType: .video).first else { return false }
      let duration = try await v.load(.duration)
      let range = CMTimeRange(start: .zero, duration: duration)
      guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return false }
      try cv.insertTimeRange(range, of: vt, at: .zero)
      cv.preferredTransform = try await vt.load(.preferredTransform)
      if let at = try await a.loadTracks(withMediaType: .audio).first,
         let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
        let ad = try await a.load(.duration)
        try ca.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(ad, duration)), of: at, at: .zero)
      }
      guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { return false }
      export.outputURL = out
      export.outputFileType = .mov
      await export.export()
      return export.status == .completed
    } catch {
      return false
    }
  }

  // MARK: ARSessionDelegate (on `queue`)

  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    let state = frame.camera.trackingState
    let ok: Bool
    if case .normal = state { ok = true } else { ok = false }
    if ok != tracking { DispatchQueue.main.async { self.tracking = ok; self.status = ok ? "Tracking" : "Finding position · move slowly" } }
    if usesMap, ok, linedUp == false { DispatchQueue.main.async { self.linedUp = true } }
    guard recording else { return }
    let ts = frame.timestamp
    if firstTime == nil {
      firstTime = ts
      startWriter(frame)
    }
    guard let first = firstTime else { return }
    let t = ts - first
    // video at up to 30 frames a second
    if ts - lastFrameTime >= 1.0 / 31, let input, let adaptor, input.isReadyForMoreMediaData {
      if adaptor.append(frame.capturedImage, withPresentationTime: CMTime(seconds: ts, preferredTimescale: 600)) { lastFrameTime = ts }
    }
    // pose and LiDAR hits 10 times a second
    if t - lastSample >= 0.1 {
      lastSample = t
      let m = frame.camera.transform
      let p = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
      let look = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
      func hit(_ x: CGFloat, _ y: CGFloat) -> [Float]? {
        let q = frame.raycastQuery(from: CGPoint(x: x, y: y), allowing: .estimatedPlane, alignment: .any)
        guard let r = session.raycast(q).first else { return nil }
        let h = r.worldTransform.columns.3
        return simd_distance(SIMD3(h.x, h.y, h.z), p) < 12 ? [h.x, h.y, h.z] : nil
      }
      // portrait screen left → right is the sensor image's y axis
      let across: [CGFloat] = [0.1, 0.3, 0.7, 0.9], low: [CGFloat] = [0.25, 0.5, 0.75]
      let side = across.compactMap { hit(0.5, $0) } + low.compactMap { hit(0.75, $0) }
      track.samples.append(WalkSample(t: t, p: [p.x, p.y, p.z], look: [look.x, look.y, look.z], hit: hit(0.5, 0.5), side: side.isEmpty ? nil : side,
                                      cam: (0..<4).flatMap { c in (0..<4).map { r in m[c][r] } }))
      var add = 0.0
      if let lp = lastPos { add = Double(simd_length(SIMD2(p.x - lp.x, p.z - lp.z))) }
      lastPos = p
      let mem = Diagnostics.memoryFootprintMB() ?? 0
      let left = Double(os_proc_available_memory()) / 1_048_576
      let pct = left > 0 ? Int(mem / (mem + left) * 100) : 0
      DispatchQueue.main.async {
        self.seconds = t
        self.metres += add
        self.memoryPercent = pct
      }
    }
  }

  private func startWriter(_ frame: ARFrame) {
    let w = CVPixelBufferGetWidth(frame.capturedImage), h = CVPixelBufferGetHeight(frame.capturedImage)
    try? FileManager.default.removeItem(at: videoURL)
    guard let writer = try? AVAssetWriter(outputURL: videoURL, fileType: .mov) else { return }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
      AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000],
    ])
    input.expectsMediaDataInRealTime = true
    input.transform = CGAffineTransform(rotationAngle: .pi / 2) // sensor is landscape; the phone is held upright
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    guard writer.canAdd(input) else { return }
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: CMTime(seconds: frame.timestamp, preferredTimescale: 600))
    self.writer = writer; self.input = input; self.adaptor = adaptor
    let k = frame.camera.intrinsics
    track.intrinsics = (0..<3).flatMap { c in (0..<3).map { r in k[c][r] } }
    track.width = w; track.height = h
  }

  // MARK: location

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let l = locations.last else { return }
    queue.async {
      self.track.latitude = l.coordinate.latitude
      self.track.longitude = l.coordinate.longitude
      self.track.accuracy = l.horizontalAccuracy
    }
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways { manager.requestLocation() }
  }
}

// MARK: - Recording screen

private struct ARPreview: UIViewRepresentable {
  let session: ARSession
  func makeUIView(context: Context) -> ARSCNView {
    let v = ARSCNView(frame: .zero)
    v.session = session
    v.automaticallyUpdatesLighting = false
    return v
  }
  func updateUIView(_ v: ARSCNView, context: Context) {}
}

struct WalkRecordScreen: View {
  /// the site (build 41: labels and lining up with the zone's scans); nil = plain tracked walk
  var houseURL: URL? = nil
  /// merged video + track, or nil when cancelled
  let onDone: (URL?, WalkTrackFile?) -> Void
  @StateObject private var rec = WalkRecorder()
  @State private var saving = false
  @State private var labeler: Labeler?
  @State private var zoneName: String?

  var body: some View {
    ZStack {
      ARPreview(session: rec.session).ignoresSafeArea()
      Image(systemName: "plus").font(.system(size: 28, weight: .light)).foregroundStyle(.white).shadow(radius: 2)
      VStack {
        HStack {
          Button { rec.cancel(); onDone(nil, nil) } label: { Image(systemName: "xmark").font(.title3.bold()).frame(width: 44, height: 44) }
            .foregroundStyle(.white).background(.black.opacity(0.4), in: Circle())
          Spacer()
          HStack(spacing: 8) {
            if rec.recording { Circle().fill(.red).frame(width: 10, height: 10) }
            Text(rec.recording ? WalkVideoPlayer.clock(rec.seconds) + String(format: " · %.0f m walked", rec.metres) : rec.status)
              .font(.subheadline.monospacedDigit().weight(.semibold))
            if rec.recording {
              Label("\(rec.memoryPercent)%", systemImage: "memorychip").font(.caption.weight(.bold).monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(rec.memoryPercent >= 85 ? Color.red : (rec.memoryPercent >= 75 ? Color.orange : Color.white.opacity(0.2)), in: Capsule())
            }
          }
          .foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 8).background(.black.opacity(0.5), in: Capsule())
        }.padding(.horizontal, 16).padding(.top, 8)
        Spacer()
        Text(rec.recording ? "Point the cross at each item and say \u{201C}That is the delivery main, DN200\u{201D}. Walk round the outside too." : "Walk slowly. Point the cross at things as you name them.")
          .font(.footnote.weight(.semibold)).multilineTextAlignment(.center).lineLimit(3)
          .foregroundStyle(.white).padding(10).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 10)).padding(.horizontal, 24)
        Button {
          if rec.recording { stop() } else { rec.beginRecording() }
        } label: {
          ZStack {
            Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
            if rec.recording { RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 30, height: 30) } else { Circle().fill(.red).frame(width: 62, height: 62) }
          }
        }
        .disabled(saving || (!rec.recording && !rec.tracking))
        .opacity(!rec.recording && !rec.tracking ? 0.5 : 1)
        .padding(.vertical, 20)
        .accessibilityLabel(rec.recording ? "Stop recording" : "Start recording")
      }
      if saving { ProgressView("Saving the video…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) }
    }
    .overlay(alignment: .bottom) {
      if let labeler {
        VStack(spacing: 6) {
          LabelStrip(labeler: labeler) { LabelAim.now(rec.session) }
          HStack { LabelButton(labeler: labeler); Spacer() }.padding(.leading, 16)
        }
        .padding(.bottom, 130)
      }
    }
    .overlay(alignment: .top) {
      if let l = rec.linedUp {
        Text(l ? "Lined up with the scans of \(zoneName ?? "the site")" : "Finding the scans of \(zoneName ?? "the site")… walk past something you scanned. Recording still works, but the walk won't line up.")
          .font(.caption.weight(.semibold)).multilineTextAlignment(.center)
          .foregroundStyle(.white).padding(8)
          .background((l ? Color.green : Color.orange).opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
          .padding(.top, 64).padding(.horizontal, 24)
      }
    }
    .onChange(of: rec.linedUp) { _, l in labeler?.linedUp = l }
    .task { await startWithZone() }
    .onChange(of: rec.memoryPercent) { _, p in if p >= 90 && rec.recording { stop() } }
    .statusBarHidden()
  }

  /// line up with the zone scanned last (its saved world map), then start the camera
  private func startWithZone() async {
    guard let houseURL, let house = try? HouseProject.load(url: houseURL) else { rec.start(); return }
    let zone = house.zones.filter { $0.worldMap != nil }.max { ($0.worldMapUpdatedAt ?? .distantPast) < ($1.worldMapUpdatedAt ?? .distantPast) }
    let l = Labeler(houseURL: houseURL, houseName: house.name, zone: zone?.id, session: "walk-" + SiteIO.newID(), src: "walk")
    labeler = l
    guard let zone, let url = house.worldMapURL(zone: zone) else { rec.start(); return }
    zoneName = zone.name
    let map = await Task.detached(priority: .userInitiated) { try? WorldMapFile.load(url) }.value
    l.linedUp = map == nil ? nil : false
    rec.start(worldMap: map)
  }

  private func stop() {
    guard !saving else { return }
    saving = true
    Task {
      let result = await rec.finish()
      saving = false
      onDone(result?.0, result?.1)
    }
  }
}

// MARK: - Site plan (from the tracked walk videos)

struct SitePlanData {
  struct Pin { var name: String; var e: Double; var n: Double; var t: Double }
  var video: WalkVideo
  /// plan points in metres: e = east, n = north
  var path: [(e: Double, n: Double)] = []
  var outline: [(e: Double, n: Double)] = []
  var pins: [Pin] = []
  var latitude: Double?
  var longitude: Double?
  var headingAligned = true

  var bounds: (minE: Double, maxE: Double, minN: Double, maxN: Double) {
    let all = path + outline + pins.map { (e: $0.e, n: $0.n) }
    guard !all.isEmpty else { return (-5, 5, -5, 5) }
    let es = all.map { $0.e }, ns = all.map { $0.n }
    return (es.min()!, es.max()!, ns.min()!, ns.max()!)
  }

  static func make(_ video: WalkVideo, folder: URL) -> SitePlanData? {
    guard let tp = video.track, SiteIO.isSafe(tp), let track = WalkTrackFile.load(folder.appendingPathComponent(tp)), !track.samples.isEmpty else { return nil }
    var d = SitePlanData(video: video)
    d.latitude = track.latitude; d.longitude = track.longitude; d.headingAligned = track.headingAligned
    func plan(_ p: [Float]) -> (e: Double, n: Double) { (Double(p[0]), Double(-p[2])) }
    d.path = track.samples.map { plan($0.p) }
    for s in track.samples {
      if let h = s.hit { d.outline.append(plan(h)) }
      for h in s.side ?? [] where h.count == 3 { d.outline.append(plan(h)) }
    }
    // names: the line where each name was said → where the cross pointed at that moment
    let lines = video.lines ?? []
    for name in video.names {
      let key = name.lowercased().split(separator: " ").prefix(2).joined(separator: " ")
      guard let line = lines.first(where: { $0.text.lowercased().contains(key) }) else { continue }
      let near = track.samples.min { abs($0.t - line.t) < abs($1.t - line.t) }!
      let p: (e: Double, n: Double)
      if let h = near.hit { p = plan(h) } else { p = plan([near.p[0] + near.look[0] * 1.5, near.p[1], near.p[2] + near.look[2] * 1.5]) }
      d.pins.append(Pin(name: name, e: p.e, n: p.n, t: line.t))
    }
    return d
  }

  /// smallest standard scale that fits the drawing area (points, 1 pt = 1/72 inch)
  func scale(fitting w: Double, _ h: Double) -> Int {
    let b = bounds
    let mW = max(b.maxE - b.minE, 1) * 1000, mH = max(b.maxN - b.minN, 1) * 1000 // mm
    for s in [20, 50, 100, 200, 250, 500, 1000, 2000, 5000] {
      if mW / Double(s) * 72 / 25.4 <= w && mH / Double(s) * 72 / 25.4 <= h { return s }
    }
    return 10000
  }
}

enum SitePlanExport {
  static func pdf(_ d: SitePlanData, site: SiteFile) -> URL? {
    let page = CGRect(x: 0, y: 0, width: 1191, height: 842) // A3 landscape
    let blue = UIColor(red: 0.08, green: 0.34, blue: 0.63, alpha: 1)
    let name = (site.jobNumber.isEmpty ? "Site" : site.jobNumber) + " site plan.pdf"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    let area = CGRect(x: 40, y: 40, width: 1191 - 80, height: 842 - 80 - 90)
    let s = d.scale(fitting: Double(area.width) - 40, Double(area.height) - 40)
    let ptPerM = 1000.0 / Double(s) * 72 / 25.4
    let b = d.bounds
    let cx = (b.minE + b.maxE) / 2, cy = (b.minN + b.maxN) / 2
    func pt(_ e: Double, _ n: Double) -> CGPoint {
      CGPoint(x: Double(area.midX) + (e - cx) * ptPerM, y: Double(area.midY) - (n - cy) * ptPerM)
    }
    func text(_ s: String, _ p: CGPoint, _ size: CGFloat, _ weight: UIFont.Weight = .regular, _ color: UIColor = .black) {
      NSAttributedString(string: s, attributes: [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color]).draw(at: p)
    }
    do {
      try UIGraphicsPDFRenderer(bounds: page).writePDF(to: url) { ctx in
        ctx.beginPage()
        let g = ctx.cgContext
        UIColor.black.setStroke()
        g.setLineWidth(1); g.stroke(page.insetBy(dx: 20, dy: 20))
        // outline points
        UIColor(white: 0.55, alpha: 1).setFill()
        for o in d.outline { let p = pt(o.e, o.n); g.fillEllipse(in: CGRect(x: p.x - 0.7, y: p.y - 0.7, width: 1.4, height: 1.4)) }
        // walking path
        if let f = d.path.first {
          blue.setStroke(); g.setLineWidth(1.2); g.setLineDash(phase: 0, lengths: [4, 3])
          g.move(to: pt(f.e, f.n)); for p in d.path.dropFirst() { g.addLine(to: pt(p.e, p.n)) }
          g.strokePath(); g.setLineDash(phase: 0, lengths: [])
          let sp = pt(f.e, f.n)
          blue.setFill(); g.fillEllipse(in: CGRect(x: sp.x - 4, y: sp.y - 4, width: 8, height: 8))
          text("Start", CGPoint(x: sp.x + 6, y: sp.y - 6), 8, .semibold, blue)
        }
        // named items
        for p in d.pins {
          let q = pt(p.e, p.n)
          UIColor.systemRed.setFill(); g.fillEllipse(in: CGRect(x: q.x - 3.5, y: q.y - 3.5, width: 7, height: 7))
          text(p.name, CGPoint(x: q.x + 6, y: q.y - 6), 8, .semibold)
        }
        // north arrow
        let na = CGPoint(x: area.maxX - 30, y: area.minY + 40)
        g.setLineWidth(1.5); UIColor.black.setStroke(); UIColor.black.setFill()
        g.move(to: CGPoint(x: na.x, y: na.y + 25)); g.addLine(to: CGPoint(x: na.x, y: na.y - 20)); g.strokePath()
        g.move(to: CGPoint(x: na.x, y: na.y - 25)); g.addLine(to: CGPoint(x: na.x - 7, y: na.y - 10)); g.addLine(to: CGPoint(x: na.x + 7, y: na.y - 10)); g.closePath(); g.fillPath()
        text(d.headingAligned ? "N" : "N?", CGPoint(x: na.x - 5, y: na.y - 42), 12, .bold)
        // scale bar (5 m or 10 m)
        let barM = ptPerM * 5 > 60 ? 5.0 : (ptPerM * 10 > 60 ? 10.0 : 20.0)
        let sb = CGPoint(x: area.minX + 20, y: area.maxY - 20)
        g.setLineWidth(3); g.move(to: sb); g.addLine(to: CGPoint(x: sb.x + barM * ptPerM, y: sb.y)); g.strokePath()
        text(String(format: "0      %.0f m", barM), CGPoint(x: sb.x, y: sb.y + 4), 8)
        // title block
        let tb = CGRect(x: page.width - 20 - 420, y: page.height - 20 - 90, width: 420, height: 90)
        g.setLineWidth(1); g.stroke(tb)
        text("CLARITY", CGPoint(x: tb.minX + 10, y: tb.minY + 8), 18, .heavy, blue)
        text("Site plan from walk video", CGPoint(x: tb.minX + 120, y: tb.minY + 10), 12, .bold)
        text("\(site.jobNumber)  \(site.siteName)", CGPoint(x: tb.minX + 10, y: tb.minY + 36), 11)
        text("Scale 1:\(s) at A3 · \(Date().formatted(date: .abbreviated, time: .omitted)) · approx. ±0.5 m, check with tape", CGPoint(x: tb.minX + 10, y: tb.minY + 54), 8)
        if let la = d.latitude, let lo = d.longitude { text(String(format: "GPS %.6f, %.6f", la, lo), CGPoint(x: tb.minX + 10, y: tb.minY + 68), 8) }
        text("Blue dashed: walking path · grey dots: walls/fences/tanks seen · red: items named in the video", CGPoint(x: 40, y: page.height - 20 - 14), 8, .regular, UIColor(white: 0.35, alpha: 1))
      }
      return url
    } catch { return nil }
  }

  /// DXF (R12, millimetres, north = +Y) for Inventor / AutoCAD
  static func dxf(_ d: SitePlanData, site: SiteFile) -> URL? {
    var o = "0\nSECTION\n2\nHEADER\n9\n$ACADVER\n1\nAC1009\n9\n$INSUNITS\n70\n4\n0\nENDSEC\n"
    o += "0\nSECTION\n2\nTABLES\n0\nTABLE\n2\nLAYER\n70\n4\n"
    for (n, c) in [("WALK_PATH", 5), ("OUTLINE_POINTS", 8), ("ITEMS", 1), ("TEXT", 7)] {
      o += "0\nLAYER\n2\n\(n)\n70\n0\n62\n\(c)\n6\nCONTINUOUS\n"
    }
    o += "0\nENDTAB\n0\nENDSEC\n0\nSECTION\n2\nENTITIES\n"
    func f(_ v: Double) -> String { String(format: "%.1f", v * 1000) }
    for (a, b) in zip(d.path, d.path.dropFirst()) {
      o += "0\nLINE\n8\nWALK_PATH\n10\n\(f(a.e))\n20\n\(f(a.n))\n30\n0\n11\n\(f(b.e))\n21\n\(f(b.n))\n31\n0\n"
    }
    for p in d.outline { o += "0\nPOINT\n8\nOUTLINE_POINTS\n10\n\(f(p.e))\n20\n\(f(p.n))\n30\n0\n" }
    for p in d.pins {
      o += "0\nCIRCLE\n8\nITEMS\n10\n\(f(p.e))\n20\n\(f(p.n))\n30\n0\n40\n150\n"
      let safe = p.name.replacingOccurrences(of: "\n", with: " ")
      o += "0\nTEXT\n8\nTEXT\n10\n\(f(p.e + 0.25))\n20\n\(f(p.n + 0.1))\n30\n0\n40\n200\n1\n\(safe)\n"
    }
    if let la = d.latitude, let lo = d.longitude, let s = d.path.first {
      o += "0\nTEXT\n8\nTEXT\n10\n\(f(s.e))\n20\n\(f(s.n - 1))\n30\n0\n40\n200\n1\n" + String(format: "Start GPS %.6f, %.6f", la, lo) + "\n"
    }
    o += "0\nENDSEC\n0\nEOF\n"
    let name = (site.jobNumber.isEmpty ? "Site" : site.jobNumber) + " site plan.dxf"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    do { try o.write(to: url, atomically: true, encoding: .utf8); return url } catch { return nil }
  }
}

struct SitePlanScreen: View {
  @ObservedObject var store: SiteStore
  @State private var chosen: String?
  @State private var share: SiteShare?
  @State private var playAt: (WalkVideo, Double)?

  private var tracked: [WalkVideo] { store.site.videos.filter { $0.track != nil }.sorted { $0.createdAt > $1.createdAt } }
  private var data: SitePlanData? {
    guard let v = tracked.first(where: { $0.id == chosen }) ?? tracked.first else { return nil }
    return SitePlanData.make(v, folder: store.folder)
  }

  var body: some View {
    VStack(spacing: 0) {
      if tracked.isEmpty {
        ContentUnavailableView("No tracked walk video yet", systemImage: "map",
                               description: Text("Record a walk video with tracking (Walk-around video › Record walk video with tracking). The plan is drawn from where you walked and what you pointed at."))
      } else if let d = data {
        if tracked.count > 1 {
          Picker("Video", selection: Binding(get: { chosen ?? tracked.first?.id ?? "" }, set: { chosen = $0 })) {
            ForEach(tracked) { v in Text(v.createdAt.formatted(date: .abbreviated, time: .shortened)).tag(v.id) }
          }.pickerStyle(.menu).padding(.top, 6)
        }
        planCanvas(d).background(Color.white).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          .shadow(color: Fieldwork.ink.opacity(0.07), radius: 1.5, x: 0, y: 1).padding(12)
        List {
          Section("Items named in the video · tap to play that moment") {
            if d.pins.isEmpty { Text("No names placed yet. Say \u{201C}That is the …\u{201D} while pointing the cross at each item.").font(.footnote).foregroundStyle(.secondary) }
            ForEach(Array(d.pins.enumerated()), id: \.offset) { _, p in
              Button { playAt = (d.video, p.t) } label: {
                HStack { Image(systemName: "mappin").foregroundStyle(.red); Text(p.name); Spacer(); Text(WalkVideoPlayer.clock(p.t)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
              }.buttonStyle(.plain)
            }
          }
          Section {
            Button { if let u = SitePlanExport.pdf(d, site: store.site) { share = SiteShare(url: u) } } label: { Label("Export site plan PDF (A3)", systemImage: "doc.richtext") }
            Button { if let u = SitePlanExport.dxf(d, site: store.site) { share = SiteShare(url: u) } } label: { Label("Export DXF for Inventor", systemImage: "square.and.pencil") }
          } footer: {
            Text("Approximate (about ±0.5 m over a long walk). North from the phone's compass. Grey dots are what the LiDAR saw in the middle of the screen: walls, fences, tanks. DXF is in mm, north up.")
          }
        }
      } else {
        ContentUnavailableView("The walk couldn't be read", systemImage: "exclamationmark.triangle")
      }
    }
    .clarityScreen()
    .navigationTitle("Site plan")
    .navigationBarTitleDisplayMode(.inline)
    .sheet(item: $share) { s in ShareSheet(items: [s.url]) }
    .navigationDestination(isPresented: Binding(get: { playAt != nil }, set: { if !$0 { playAt = nil } })) {
      if let playAt { WalkVideoPlayer(store: store, video: playAt.0, startAt: playAt.1) }
    }
  }

  private func planCanvas(_ d: SitePlanData) -> some View {
    Canvas { ctx, size in
      let b = d.bounds
      let w = max(b.maxE - b.minE, 1), h = max(b.maxN - b.minN, 1)
      let k = min(Double(size.width - 40) / w, Double(size.height - 40) / h)
      let cx = (b.minE + b.maxE) / 2, cy = (b.minN + b.maxN) / 2
      func pt(_ e: Double, _ n: Double) -> CGPoint { CGPoint(x: Double(size.width) / 2 + (e - cx) * k, y: Double(size.height) / 2 - (n - cy) * k) }
      for o in d.outline { let p = pt(o.e, o.n); ctx.fill(Path(ellipseIn: CGRect(x: p.x - 0.8, y: p.y - 0.8, width: 1.6, height: 1.6)), with: .color(.gray)) }
      var path = Path()
      if let f = d.path.first { path.move(to: pt(f.e, f.n)); for p in d.path.dropFirst() { path.addLine(to: pt(p.e, p.n)) } }
      ctx.stroke(path, with: .color(.blue), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
      for p in d.pins {
        let q = pt(p.e, p.n)
        ctx.fill(Path(ellipseIn: CGRect(x: q.x - 4, y: q.y - 4, width: 8, height: 8)), with: .color(.red))
        ctx.draw(Text(p.name).font(.system(size: 9, weight: .semibold)), at: CGPoint(x: q.x + 6, y: q.y), anchor: .leading)
      }
      ctx.draw(Text("N ↑").font(.caption.bold()), at: CGPoint(x: size.width - 24, y: 16))
      let bar = k * 5
      var sb = Path(); sb.move(to: CGPoint(x: 14, y: size.height - 14)); sb.addLine(to: CGPoint(x: 14 + bar, y: size.height - 14))
      ctx.stroke(sb, with: .color(.black), lineWidth: 3)
      ctx.draw(Text("5 m").font(.caption2), at: CGPoint(x: 14 + bar + 6, y: size.height - 14), anchor: .leading)
    }
    .frame(height: 320)
  }
}

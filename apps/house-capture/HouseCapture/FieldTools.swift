import ARKit
import AVFoundation
import CoreImage
import ImageIO
import Metal
import RoomPlan
import Speech
import SwiftUI
import Vision

// Clarity field tools, added on top of House Capture:
//  • Voice tape notes: hold the mic, say "flange to flange 620", the note is pinned where the
//    crosshair points (LiDAR hit) together with a photo.
//  • Label reader: reads pump / motor / valve nameplates and markings (on-device text recognition).
//  • Missed-spot check: lists the parts of each wall the LiDAR hasn't seen yet, before you finish.
// Notes are saved to notes/notes.json in the session and travel with "Share room (.zip)".

// MARK: - Saved notes

struct FieldNote: Codable, Identifiable, Equatable {
  enum Kind: String, Codable { case voice, label, text, level, tape, slope, opening, pipe }
  var id: String
  var kind: Kind
  var text: String
  /// room index in the session (same as photos.json "room")
  var room: Int
  var roomName: String
  /// ARKit world point (metres) the crosshair pointed at, if the LiDAR found a surface there
  var position: [Float]?
  /// camera-to-world transform when the note was taken, column-major (like photos.json)
  var camera: [Float]
  /// camera intrinsics, column-major
  var intrinsics: [Float]?
  /// notes/note-<id>.jpg, camera sensor orientation (like the scan photos)
  var photo: String?
  var width: Int?
  var height: Int?
  var createdAt: Date
  /// level notes: millimetres above (+) or below (-) the site datum. The datum note holds its own level
  /// against the site datum (0 for the first datum of a site, or the number typed when the datum is
  /// carried into another scan), so every level in every area is against the same site datum.
  var level: Float? = nil
  var datum: Bool? = nil
  /// tape notes: second point (world metres), straight distance and height difference B - A (mm)
  var tapeTo: [Float]? = nil
  var distance: Float? = nil
  var rise: Float? = nil
  /// slope notes: angle in degrees from level (+ = rising towards the top of the phone)
  var slope: Float? = nil
  /// opening notes: clear width and height (mm) from two diagonal corners, sill above the datum (mm),
  /// and which item from the walk-around "to measure" list it answers ("Window 2")
  var openW: Float? = nil
  var openH: Float? = nil
  var sill: Float? = nil
  var tag: String? = nil
  /// pipe notes (PipeGauge): outside diameter and spread (mm), suggested DN, axis direction (world, unit)
  var pipeOD: Float? = nil
  var pipeSpread: Float? = nil
  var pipeDN: Int? = nil
  var pipeAxis: [Float]? = nil
}

enum FieldNotesFile {
  static let path = "notes/notes.json"

  static func load(_ bundle: ScanBundle) -> [FieldNote] {
    guard let data = try? Data(contentsOf: bundle.file(path)) else { return [] }
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return (try? d.decode([FieldNote].self, from: data)) ?? []
  }

  static func save(_ notes: [FieldNote], in bundle: ScanBundle) throws {
    let url = bundle.file(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    e.dateEncodingStrategy = .iso8601
    try e.encode(notes).write(to: url, options: .atomic)
  }

  /// only our own file names: imported bundles are untrusted
  static func isSafePhotoPath(_ p: String) -> Bool {
    p.hasPrefix("notes/note-") && p.hasSuffix(".jpg") && !p.contains("..") && p.split(separator: "/").count == 2
  }
}

extension ScanBundle {
  /// Copies one room's field notes (and their photos) into an exported room bundle.
  func exportNotes(room index: Int, to output: ScanBundle) throws {
    let notes = FieldNotesFile.load(self).filter { $0.room == index }
    guard !notes.isEmpty else { return }
    let fm = FileManager.default
    var kept: [FieldNote] = []
    for var n in notes {
      if let p = n.photo {
        if FieldNotesFile.isSafePhotoPath(p), fm.fileExists(atPath: file(p).path) {
          let target = output.file(p)
          try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
          if !fm.fileExists(atPath: target.path) { try fm.copyItem(at: file(p), to: target) }
        } else {
          n.photo = nil
        }
      }
      kept.append(n)
    }
    try FieldNotesFile.save(kept, in: output)
  }
}

// MARK: - Missed-spot report

struct GapReport: Identifiable {
  struct Wall: Identifiable {
    let id = UUID()
    var title: String
    var percent: Int
    var missing: [String]
  }
  let id = UUID()
  var walls: [Wall]
  var notes: [String]
  var summary: String
}

/// A RoomPlan surface reduced to what the gap check needs (safe to hand to a background task)
struct SurfaceBox {
  var transform: simd_float4x4
  var size: SIMD3<Float>
}

// MARK: - Controller

/// Tape and Opening: while one is switched on, the big camera button marks the points instead of taking a photo
@MainActor
final class PointMode: ObservableObject {
  enum Tool { case tape, opening, pipe }
  static let shared = PointMode()
  @Published var armed: Tool?
  /// set point A / B (or corner 1 / 2) where the crosshair points
  var onShutter: (() -> Void)?
  /// "Set point A", "Set point B"…
  @Published var shutterLabel = ""
}

@MainActor
final class FieldTools: ObservableObject {
  struct Shot {
    var camera: simd_float4x4
    var intrinsics: simd_float3x3
    var position: SIMD3<Float>?
    var jpeg: Data?
    var width: Int
    var height: Int
  }

  struct Draft: Identifiable {
    let id = UUID()
    var kind: FieldNote.Kind
    var text: String
    var lines: [String] = []
    var shot: Shot?
    var level: Float? = nil
    var datum = false
    var tapeTo: SIMD3<Float>? = nil
    var distance: Float? = nil
    var rise: Float? = nil
    var slope: Float? = nil
    var openW: Float? = nil
    var openH: Float? = nil
    var sill: Float? = nil
    var pipe: PipeGauge.Result? = nil
  }

  @Published private(set) var notes: [FieldNote] = []
  @Published private(set) var listening = false
  @Published private(set) var transcript = ""
  @Published var draft: Draft?
  @Published private(set) var reading = false
  @Published private(set) var checking = false
  @Published var gapReport: GapReport?
  @Published var message: String?
  /// names from the site's walk-around videos (Site register), offered as quick picks
  @Published private(set) var context: [String] = []
  /// tape: point A while waiting for point B, and the live distance to the crosshair
  @Published private(set) var tapeStart: SIMD3<Float>?
  @Published private(set) var liveTape: String?
  @Published private(set) var livePipe: String?
  private var pipeReadings: [PipeGauge.Result] = []
  private var pipeShot: Shot?
  @Published var showingSlope = false
  /// opening: first corner while waiting for the diagonal corner, and the live size
  @Published private(set) var openStart: SIMD3<Float>?
  @Published private(set) var liveOpen: String?
  /// openings/windows/doors said in the walk-around video and not measured yet
  @Published private(set) var toMeasure: [ToMeasure] = []
  @Published var showingToMeasure = false
  private var openShot: Shot?
  private var openTask: Task<Void, Never>?
  private var tapeShot: Shot?
  private var tapeTask: Task<Void, Never>?

  private weak var controller: CaptureController?
  /// build 41: "label <type> [tag]" said into the mic labels what the cross points at
  var onVoiceLabel: ((LabelType, String?) -> Void)?
  private let speech: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "en-ZA")) ?? SFSpeechRecognizer()
  private let audio = AVAudioEngine()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var pendingShot: Shot?
  private var wantsListening = false
  private var awaitingFinal = false
  private var messageTask: Task<Void, Never>?
  private static let ci = CIContext()

  init(controller: CaptureController) {
    self.controller = controller
    notes = FieldNotesFile.load(controller.bundle)
    context = SiteIO.contextNames(controller.house.url)
    refreshToMeasure()
    PointMode.shared.armed = nil
    PointMode.shared.onShutter = { [weak self] in self?.shutterPressed() }
  }

  // MARK: camera button as the point button

  func armTape() {
    guard draft == nil, !listening else { return }
    if PointMode.shared.armed == .tape { cancelTape(); return }
    cancelOpening(); cancelPipe()
    PointMode.shared.armed = .tape
    PointMode.shared.shutterLabel = "Point A"
    liveTape = "Tape · aim at point A, press the button"
  }

  func armOpening() {
    guard draft == nil, !listening else { return }
    if PointMode.shared.armed == .opening { cancelOpening(); return }
    cancelTape(); cancelPipe()
    PointMode.shared.armed = .opening
    PointMode.shared.shutterLabel = "Corner 1"
    liveOpen = "Opening · aim at a corner, press the button"
  }

  func armPipe() {
    guard draft == nil, !listening else { return }
    if PointMode.shared.armed == .pipe { cancelPipe(); return }
    cancelTape(); cancelOpening()
    PointMode.shared.armed = .pipe
    PointMode.shared.shutterLabel = "Pipe"
    livePipe = "Pipe 1/3 · aim at the middle, press the button"
  }

  func cancelPipe() {
    livePipe = nil
    pipeReadings = []
    if PointMode.shared.armed == .pipe { PointMode.shared.armed = nil }
  }

  /// each press adds a reading; after 3 (from different spots) the note opens with the median
  func pipeTap() {
    guard draft == nil, let c = controller, let frame = c.arSession.currentFrame else { return }
    guard let hit = crosshairHit() else { show("Aim the crosshair at the pipe."); return }
    do {
      let r = try PipeGauge.measureOrThrow(frame: frame, at: hit)
      pipeReadings.append(r)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      let ods = pipeReadings.map(\.od).sorted()
      if pipeReadings.count < 3 {
        livePipe = String(format: "Pipe %ld/3 · %.0f mm · move a little, press again", pipeReadings.count + 1, r.od)
        if pipeReadings.count == 1 { pipeShot = snapshot()?.0 }
        return
      }
      var best = pipeReadings.sorted { $0.od < $1.od }[pipeReadings.count / 2]
      best.spread = max(best.spread, (ods.last! - ods.first!) / 2)
      var shot = pipeShot ?? snapshot()?.0
      shot?.position = best.front
      let text = PipeGauge.describe(best) + String(format: " [%@ mm]", ods.map { String(format: "%.0f", $0) }.joined(separator: ", "))
      draft = Draft(kind: .pipe, text: text + ": ", shot: shot, pipe: best)
      cancelPipe()
    } catch {
      livePipe = "\(error)"
    }
  }

  private func shutterPressed() {
    switch PointMode.shared.armed {
    case .tape: tapeTap()
    case .opening: openingTap()
    case .pipe: pipeTap()
    case nil: break
    }
  }

  func refreshToMeasure() {
    guard let c = controller else { return }
    toMeasure = OpeningChecklist.remaining(house: c.house, current: c.bundle)
  }

  /// quick picks for the note sheet: unmeasured openings first for an opening note
  func picks(for kind: FieldNote.Kind) -> [String] {
    kind == .opening ? toMeasure.map(\.label) + context : context
  }

  var roomNoteCount: Int {
    guard let c = controller else { return 0 }
    return notes.filter { $0.room == c.rooms.count }.count
  }

  // MARK: snapshot (crosshair hit + photo)

  private func snapshot(keepBuffer: Bool = false) -> (Shot, CVPixelBuffer?)? {
    guard let c = controller, let frame = c.arSession.currentFrame else { return nil }
    var position: SIMD3<Float>?
    let query = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
    if let hit = c.arSession.raycast(query).first {
      let t = hit.worldTransform.columns.3
      position = SIMD3(t.x, t.y, t.z)
    }
    let buffer = frame.capturedImage
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    var jpeg: Data?
    if let space = CGColorSpace(name: CGColorSpace.sRGB) {
      jpeg = Self.ci.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: space,
                                        options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
    }
    let shot = Shot(camera: frame.camera.transform, intrinsics: frame.camera.intrinsics, position: position, jpeg: jpeg, width: w, height: h)
    return (shot, keepBuffer ? buffer : nil)
  }

  // MARK: voice notes

  func startListening() {
    guard !listening, draft == nil else { return }
    wantsListening = true
    pendingShot = snapshot()?.0
    Task {
      guard await Self.permissions() else {
        show("Voice notes need the microphone and speech recognition. Allow both in Settings › Clarity Site.")
        wantsListening = false
        return
      }
      guard wantsListening else { return } // released before permission came back
      do { try beginAudio() } catch {
        show("Microphone unavailable: \(error.localizedDescription)")
        stopAudio()
      }
    }
  }

  func stopListening() {
    wantsListening = false
    guard listening else { return }
    stopAudio()
    awaitingFinal = true
    // the final transcript normally arrives within a second of releasing the button
    Task {
      try? await Task.sleep(for: .seconds(1.5))
      if awaitingFinal { finishVoiceDraft() }
    }
  }

  private static func permissions() async -> Bool {
    let speechOK: Bool = await withCheckedContinuation { c in
      SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
    }
    guard speechOK else { return false }
    return await AVAudioApplication.requestRecordPermission()
  }

  private func beginAudio() throws {
    guard let speech, speech.isAvailable else { throw CocoaError(.featureUnsupported) }
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
    try session.setActive(true, options: .notifyOthersOnDeactivation)
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    if speech.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    req.contextualStrings = ["flange", "flange to flange", "DN", "PN", "bolt", "bolts", "pipe", "valve", "gate valve",
                             "butterfly valve", "knife gate", "non-return valve", "reducer", "tee", "bend", "plinth",
                             "centre line", "millimetres", "mm", "face to face", "to wall", "floor to", "pump", "motor"]
    request = req
    let input = audio.inputNode
    let format = input.outputFormat(forBus: 0)
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak req] buffer, _ in req?.append(buffer) }
    audio.prepare()
    try audio.start()
    transcript = ""
    listening = true
    task = speech.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let done = (result?.isFinal ?? false) || error != nil
      Task { @MainActor [weak self] in self?.recognised(text, isFinal: done) }
    }
  }

  private func stopAudio() {
    if audio.isRunning { audio.stop() }
    audio.inputNode.removeTap(onBus: 0)
    request?.endAudio()
    listening = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func recognised(_ text: String?, isFinal: Bool) {
    if let text, !text.isEmpty { transcript = text }
    if isFinal && awaitingFinal { finishVoiceDraft() }
  }

  private func finishVoiceDraft() {
    awaitingFinal = false
    task?.cancel()
    task = nil
    request = nil
    let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    if let (type, tag) = LabelType.parse(text), let onVoiceLabel {
      pendingShot = nil
      transcript = ""
      onVoiceLabel(type, tag)
      return
    }
    draft = Draft(kind: .voice, text: text, shot: pendingShot)
    pendingShot = nil
  }

  /// a typed note at the crosshair (no microphone)
  func typeNote() {
    guard draft == nil, !listening else { return }
    draft = Draft(kind: .text, text: "", shot: snapshot()?.0)
  }

  // MARK: levels

  /// first tap in a session sets the datum (0) where the crosshair points; later taps give the
  /// height above or below it (ARKit's world Y is vertical)
  func markLevel() {
    guard draft == nil, !listening else { return }
    guard let shot = snapshot()?.0, let p = shot.position else {
      show("Aim the crosshair at a surface the LiDAR can see, then tap Level.")
      return
    }
    if let d = notes.last(where: { $0.datum == true }), let dp = d.position, dp.count == 3 {
      let mm = (p.y - dp[1]) * 1000 + (d.level ?? 0)
      draft = Draft(kind: .level, text: "Level \(SiteLevels.format(mm)) mm: ", shot: shot, level: mm, datum: false)
    } else if let site = controller.map({ SiteIO.load($0.house.url) }), let name = site.datumName, !name.isEmpty {
      // the site already has a datum (set in another scan): this point's level against it is typed in
      draft = Draft(kind: .level, text: "Datum (carried from \(name))", shot: shot, level: 0, datum: true)
    } else {
      draft = Draft(kind: .level, text: "Site datum 0: floor", shot: shot, level: 0, datum: true)
    }
  }

  // MARK: tape (point to point, like the Measure app)

  /// where the crosshair hits a surface right now (no photo)
  private func crosshairHit() -> SIMD3<Float>? {
    guard let c = controller, let frame = c.arSession.currentFrame else { return nil }
    let query = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
    guard let hit = c.arSession.raycast(query).first else { return nil }
    let t = hit.worldTransform.columns.3
    return SIMD3(t.x, t.y, t.z)
  }

  func tapeTap() {
    guard draft == nil, !listening else { return }
    if openStart != nil { cancelOpening() }
    guard let snap = snapshot()?.0, let p = snap.position else {
      show("Aim the crosshair at a surface the LiDAR can see, then press the camera button.")
      return
    }
    guard let a = tapeStart else {
      tapeStart = p
      tapeShot = snap
      liveTape = "Tape · A set · aim at point B, press the button"
      PointMode.shared.shutterLabel = "Point B"
      tapeTask?.cancel()
      tapeTask = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 200_000_000)
          guard let self, let a = self.tapeStart else { return }
          if let b = self.crosshairHit() {
            let d = simd_distance(a, b) * 1000, r = (b.y - a.y) * 1000
            self.liveTape = String(format: "%.0f mm  (height %@%.0f)", d, r >= 0 ? "+" : "\u{2212}", abs(r))
          }
        }
      }
      return
    }
    let d = simd_distance(a, p) * 1000
    let rise = (p.y - a.y) * 1000
    let flat = simd_length(SIMD2(p.x - a.x, p.z - a.z)) * 1000
    var text = String(format: "Tape %.0f mm (flat %.0f, height %@%.0f)", d, flat, rise >= 0 ? "+" : "\u{2212}", abs(rise))
    if let datum = notes.last(where: { $0.datum == true }), let dp = datum.position, dp.count == 3 {
      let off = datum.level ?? 0
      text += ", levels A \(SiteLevels.format((a.y - dp[1]) * 1000 + off)) / B \(SiteLevels.format((p.y - dp[1]) * 1000 + off))"
    }
    var shot = tapeShot ?? snap
    shot.position = a
    draft = Draft(kind: .tape, text: text + ": ", shot: shot, tapeTo: p, distance: d, rise: rise)
    cancelTape()
  }

  // MARK: opening (two diagonal corners)

  func openingTap() {
    guard draft == nil, !listening else { return }
    if tapeStart != nil { cancelTape() }
    guard let snap = snapshot()?.0, let p = snap.position else {
      show("Aim the crosshair at a corner of the opening (on the wall face), then press the camera button.")
      return
    }
    guard let a = openStart else {
      openStart = p
      openShot = snap
      liveOpen = "Opening · aim at the opposite corner, press the button"
      PointMode.shared.shutterLabel = "Corner 2"
      openTask?.cancel()
      openTask = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 200_000_000)
          guard let self, let a = self.openStart else { return }
          if let b = self.crosshairHit() {
            let (w, h) = Self.openingSize(a, b)
            self.liveOpen = String(format: "%.0f wide \u{00D7} %.0f high", w, h)
          }
        }
      }
      return
    }
    let (w, h) = Self.openingSize(a, p)
    var text: String
    var sill: Float?
    if h < 30 {
      text = String(format: "Flat opening, diagonal %.0f mm (for a hatch, Tape each side)", simd_distance(a, p) * 1000)
    } else {
      text = String(format: "Opening %.0f \u{00D7} %.0f mm", w, h)
      if let datum = notes.last(where: { $0.datum == true }), let dp = datum.position, dp.count == 3 {
        let s = (min(a.y, p.y) - dp[1]) * 1000 + (datum.level ?? 0)
        sill = s
        text += ", sill \(SiteLevels.format(s)) above datum"
      }
    }
    var shot = openShot ?? snap
    shot.position = a
    let next = toMeasure.first?.label
    draft = Draft(kind: .opening, text: (next.map { $0 + ": " } ?? "") + text, shot: shot, tapeTo: p,
                  distance: simd_distance(a, p) * 1000, rise: (p.y - a.y) * 1000,
                  openW: h < 30 ? nil : w, openH: h < 30 ? nil : h, sill: sill)
    cancelOpening()
  }

  /// clear width = horizontal distance between the corners, height = vertical difference (mm)
  nonisolated static func openingSize(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> (Float, Float) {
    (simd_length(SIMD2(b.x - a.x, b.z - a.z)) * 1000, abs(b.y - a.y) * 1000)
  }

  func cancelOpening() {
    openTask?.cancel()
    openTask = nil
    openStart = nil
    openShot = nil
    liveOpen = nil
    if PointMode.shared.armed == .opening { PointMode.shared.armed = nil }
  }

  func cancelTape() {
    tapeTask?.cancel()
    tapeTask = nil
    tapeStart = nil
    tapeShot = nil
    liveTape = nil
    if PointMode.shared.armed == .tape { PointMode.shared.armed = nil }
  }

  // MARK: spirit level

  func saveSlope(degrees: Float, text: String) {
    guard draft == nil else { return }
    draft = Draft(kind: .slope, text: text + ": ", shot: snapshot()?.0, slope: degrees)
  }

  // MARK: label reader

  func readLabel() {
    guard !reading, draft == nil, let snap = snapshot(keepBuffer: true), let buffer = snap.1 else {
      if controller?.arSession.currentFrame == nil { show("Camera not ready yet.") }
      return
    }
    let shot = snap.0
    reading = true
    Task.detached(priority: .userInitiated) {
      let lines = FieldTools.recognise(buffer)
      await MainActor.run {
        self.reading = false
        if lines.isEmpty {
          self.show("No text found. Move closer so the label fills the middle of the screen, and hold still.")
        } else {
          self.draft = Draft(kind: .label, text: lines.joined(separator: "\n"), lines: lines, shot: shot)
        }
      }
    }
  }

  nonisolated static func recognise(_ buffer: CVPixelBuffer) -> [String] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = false // model numbers, DN/PN codes
    req.minimumTextHeight = 0.012
    // phone held upright: the sensor image is rotated
    let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .right, options: [:])
    try? handler.perform([req])
    let found = (req.results ?? [])
      .filter { ($0.topCandidates(1).first?.confidence ?? 0) > 0.3 }
      .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
    return found.compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  // MARK: saving

  func saveDraft(text: String, datumLevel: Float? = nil) {
    guard var d = draft, let c = controller else { draft = nil; return }
    if d.datum, let datumLevel { d.level = datumLevel }
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { draft = nil; return }
    let id = Self.newID()
    var photoPath: String?
    if let jpeg = d.shot?.jpeg {
      let path = "notes/note-\(id).jpg"
      let url = c.bundle.file(path)
      do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: url, options: .atomic)
        photoPath = path
      } catch {
        show("The note's photo couldn't be saved: \(error.localizedDescription)")
      }
    }
    let note = FieldNote(
      id: id, kind: d.kind, text: clean, room: c.rooms.count, roomName: c.roomName,
      position: d.shot?.position.map { [$0.x, $0.y, $0.z] },
      camera: Self.flatten(d.shot?.camera ?? matrix_identity_float4x4),
      intrinsics: d.shot.map { Self.flatten($0.intrinsics) },
      photo: photoPath, width: d.shot?.width, height: d.shot?.height, createdAt: Date(),
      level: d.level, datum: d.datum ? true : nil,
      tapeTo: d.tapeTo.map { [$0.x, $0.y, $0.z] }, distance: d.distance, rise: d.rise, slope: d.slope,
      openW: d.openW, openH: d.openH, sill: d.sill,
      tag: d.kind == .opening ? OpeningChecklist.tag(in: clean, from: toMeasure) : nil,
      pipeOD: d.pipe?.od, pipeSpread: d.pipe?.spread,
      pipeDN: d.pipe.flatMap { PipeSizes.suggest(od: Double($0.od))?.dn },
      pipeAxis: d.pipe.map { [$0.axis.x, $0.axis.y, $0.axis.z] })
    notes.append(note)
    persist()
    draft = nil
    if d.datum {
      // the first datum of the site names the site datum; later scans carry it
      var site = SiteIO.load(c.house.url)
      if (site.datumName ?? "").isEmpty { site.datumName = clean; try? SiteIO.save(site, c.house.url) }
    }
    if d.kind == .opening { refreshToMeasure() }
    show(d.shot?.position == nil ? "Note saved (no surface under the crosshair, so it isn't pinned)" : "Note saved and pinned")
  }

  func delete(_ note: FieldNote) {
    notes.removeAll { $0.id == note.id }
    if let p = note.photo, FieldNotesFile.isSafePhotoPath(p), let c = controller {
      try? FileManager.default.removeItem(at: c.bundle.file(p))
    }
    persist()
  }

  private func persist() {
    guard let c = controller else { return }
    do { try FieldNotesFile.save(notes, in: c.bundle) } catch { show("Notes couldn't be saved: \(error.localizedDescription)") }
  }

  private static func newID() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    return f.string(from: Date()) + "-" + String(UUID().uuidString.prefix(4))
  }

  private static func flatten(_ m: simd_float4x4) -> [Float] {
    [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
  }

  private static func flatten(_ m: simd_float3x3) -> [Float] {
    [m.columns.0, m.columns.1, m.columns.2].flatMap { [$0.x, $0.y, $0.z] }
  }

  func show(_ text: String) {
    message = text
    messageTask?.cancel()
    messageTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(4))
      if !Task.isCancelled { self?.message = nil }
    }
  }

  // MARK: missed-spot check

  func checkGaps() {
    guard !checking, let c = controller else { return }
    guard let frame = c.arSession.currentFrame else { show("Camera not ready yet."); return }
    let spots = c.stats.redSpots.count
    let ceiling = c.stats.ceilingCovered
    guard let room = c.liveRoom, !room.walls.isEmpty else {
      gapReport = GapReport(walls: [], notes: [], summary: "No walls measured yet. Sweep slowly around the whole area first so the app can find the walls.")
      return
    }
    checking = true
    // LiDAR mesh in world space (every 2nd vertex is plenty for 30 cm cells)
    var points: [SIMD3<Float>] = []
    for anchor in frame.anchors.compactMap({ $0 as? ARMeshAnchor }) {
      let src = anchor.geometry.vertices
      let base = src.buffer.contents().advanced(by: src.offset)
      let t = anchor.transform
      var i = 0
      while i < src.count {
        let v = base.advanced(by: i * src.stride).assumingMemoryBound(to: Float.self)
        let w = t * SIMD4<Float>(v[0], v[1], v[2], 1)
        points.append(SIMD3(w.x, w.y, w.z))
        i += 2
      }
    }
    let walls = room.walls.map { SurfaceBox(transform: $0.transform, size: $0.dimensions) }
    let openings = (room.doors + room.windows + room.openings).map { SurfaceBox(transform: $0.transform, size: $0.dimensions) }
    let camera = frame.camera.transform
    Task.detached(priority: .userInitiated) {
      let report = FieldTools.analyse(walls: walls, openings: openings, points: points, camera: camera, photoSpots: spots, ceiling: ceiling)
      await MainActor.run {
        self.checking = false
        self.gapReport = report
      }
    }
  }

  nonisolated static func analyse(walls: [SurfaceBox], openings: [SurfaceBox], points: [SIMD3<Float>],
                                  camera: simd_float4x4, photoSpots: Int, ceiling: Float) -> GapReport {
    let cell: Float = 0.3
    let up = SIMD3<Float>(0, 1, 0)
    let camPos = SIMD3<Float>(camera.columns.3.x, camera.columns.3.y, camera.columns.3.z)
    var fwd = -SIMD3<Float>(camera.columns.2.x, 0, camera.columns.2.z)
    if simd_length(fwd) < 1e-3 { fwd = SIMD3(0, 0, -1) }
    fwd = simd_normalize(fwd)
    let camRight = simd_normalize(simd_cross(fwd, up))
    let centres = walls.map { SIMD3<Float>($0.transform.columns.3.x, $0.transform.columns.3.y, $0.transform.columns.3.z) }
    let roomCentre = centres.reduce(SIMD3<Float>(repeating: 0), +) / Float(max(centres.count, 1))


    var out: [GapReport.Wall] = []
    for (k, w) in walls.enumerated() {
      let W = w.size.x, H = w.size.y
      guard W > 0.2, H > 0.2 else { continue }
      let nx = max(1, Int((W / cell).rounded(.up))), ny = max(1, Int((H / cell).rounded(.up)))
      var seen = [Bool](repeating: false, count: nx * ny)
      var skip = [Bool](repeating: false, count: nx * ny)
      let inv = w.transform.inverse
      // doors / windows / openings in this wall are see-through: don't count them
      for o in openings {
        let c = inv * o.transform.columns.3
        guard abs(c.z) < 0.35 else { continue }
        let ox = c.x + W / 2, oy = c.y + H / 2, hw = o.size.x / 2, hh = o.size.y / 2
        for j in 0..<ny {
          for i in 0..<nx {
            let cx = (Float(i) + 0.5) * cell, cy = (Float(j) + 0.5) * cell
            if abs(cx - ox) < hw, abs(cy - oy) < hh { skip[j * nx + i] = true }
          }
        }
      }
      for p in points {
        let l = inv * SIMD4<Float>(p.x, p.y, p.z, 1)
        guard abs(l.z) < 0.15 else { continue }
        let x = l.x + W / 2, y = l.y + H / 2
        guard x >= 0, x < W, y >= 0, y < H else { continue }
        seen[min(ny - 1, Int(y / cell)) * nx + min(nx - 1, Int(x / cell))] = true
      }
      var total = 0, covered = 0
      for i in 0..<(nx * ny) where !skip[i] {
        total += 1
        if seen[i] { covered += 1 }
      }
      guard total > 0 else { continue }
      let percent = Int((Float(covered) / Float(total) * 100).rounded())

      // where the wall is, as seen from where you're standing now
      let wc = centres[k]
      var v = wc - camPos
      v.y = 0
      let angle = atan2(simd_dot(v, camRight), simd_dot(v, fwd)) * 180 / .pi
      let whereIs: String
      switch abs(angle) {
      case ..<45: whereIs = "in front of you"
      case ..<135: whereIs = angle > 0 ? "on your right" : "on your left"
      default: whereIs = "behind you"
      }
      // left / right along the wall, as seen from inside the room facing it
      var face = wc - roomCentre
      face.y = 0
      let faceRight = simd_length(face) > 1e-3 ? simd_normalize(simd_cross(simd_normalize(face), up)) : camRight
      let axis = SIMD3<Float>(w.transform.columns.0.x, w.transform.columns.0.y, w.transform.columns.0.z)
      let flip = simd_dot(axis, faceRight) < 0 // local x runs right-to-left as you face the wall

      var missing: [String] = []
      if percent < 15 {
        missing.append("Almost nothing seen on this wall yet")
      } else {
        // height bands with less than half seen
        var rowGap = [Bool](repeating: false, count: ny)
        for j in 0..<ny {
          let cells = (0..<nx).filter { !skip[j * nx + $0] }
          guard !cells.isEmpty else { continue }
          let s = cells.filter { seen[j * nx + $0] }.count
          rowGap[j] = Float(s) < Float(cells.count) * 0.5
        }
        var j = 0
        while j < ny {
          if rowGap[j] {
            var e = j
            while e + 1 < ny && rowGap[e + 1] { e += 1 }
            let lo = Float(j) * cell, hi = min(H, Float(e + 1) * cell)
            let what = lo < 0.05 ? "bottom" : (hi > H - 0.05 ? "top" : "band")
            missing.append("\(what.capitalized) \(Int(lo * 1000))–\(Int(hi * 1000)) mm high not seen")
            j = e + 1
          } else { j += 1 }
        }
        // stretches along the wall (in the rows that aren't already reported)
        let rows = (0..<ny).filter { !rowGap[$0] }
        if !rows.isEmpty {
          var colGap = [Bool](repeating: false, count: nx)
          for i in 0..<nx {
            let cells = rows.filter { !skip[$0 * nx + i] }
            guard !cells.isEmpty else { continue }
            let s = cells.filter { seen[$0 * nx + i] }.count
            colGap[i] = Float(s) < Float(cells.count) * 0.4
          }
          var i = 0
          while i < nx {
            if colGap[i] {
              var e = i
              while e + 1 < nx && colGap[e + 1] { e += 1 }
              var lo = Float(i) * cell, hi = min(W, Float(e + 1) * cell)
              if flip { (lo, hi) = (W - hi, W - lo) }
              let part: String
              if lo < 0.05 { part = "left end" } else if hi > W - 0.05 { part = "right end" } else { part = "middle part" }
              missing.append("The \(part) (\(Int(lo * 1000))–\(Int(hi * 1000)) mm from the left corner) not seen")
              i = e + 1
            } else { i += 1 }
          }
        }
      }
      out.append(.init(title: "\(Int(W * 1000)) mm wall \(whereIs)", percent: percent, missing: missing))
    }
    out.sort { $0.percent < $1.percent }
    var extra: [String] = []
    if photoSpots > 0 { extra.append("\(photoSpots) small area\(photoSpots == 1 ? "" : "s") still need a sharp photo (red dots on the map, top right).") }
    if ceiling < 0.6 { extra.append("Ceiling photo detail is only \(Int(ceiling * 100))%: tilt the phone up and sweep the ceiling and wall tops.") }
    let gaps = out.filter { !$0.missing.isEmpty }.count
    let summary: String
    if out.isEmpty {
      summary = "No walls measured yet."
    } else if gaps == 0 {
      summary = "All \(out.count) walls look fully scanned."
    } else {
      summary = "\(gaps) of \(out.count) walls have parts the LiDAR hasn't seen. Scan those before finishing."
    }
    return GapReport(walls: out, notes: extra, summary: summary)
  }
}

// MARK: - UI

/// Crosshair + field tool buttons over the camera view while scanning
struct FieldToolsOverlay: View {
  @ObservedObject var controller: CaptureController
  @StateObject private var tools: FieldTools
  @State private var pressing = false
  @State private var showingNotes = false
  @State private var toolsOpen = false
  @State private var showMore = false
  @ObservedObject private var pointMode = PointMode.shared

  @StateObject private var labeler: Labeler

  init(controller: CaptureController) {
    self.controller = controller
    _tools = StateObject(wrappedValue: FieldTools(controller: controller))
    _labeler = StateObject(wrappedValue: Labeler(houseURL: controller.house.url, houseName: controller.house.name,
                                                 zone: controller.plan.zoneID, session: controller.plan.sessionID))
  }

  private var active: Bool { controller.phase == .scanning && !controller.paused }

  var body: some View {
    ZStack {
      if active {
        crosshair
        // tool drawer: a tab on the left edge slides it out; less-used tools sit under More
        HStack(spacing: 0) {
          if toolsOpen {
            VStack(spacing: 2) {
              toolButton("arrow.left.and.right", label: "Tape", on: pointMode.armed == .tape) { tools.armTape() }
              toolButton("circle.circle", label: "Pipe", on: pointMode.armed == .pipe) { tools.armPipe() }
              toolButton("ruler", label: "Level") { tools.markLevel() }
              toolButton("level", label: "Slope") { tools.showingSlope = true }
              toolButton(tools.reading ? "hourglass" : "text.viewfinder", label: "Read text") { tools.readLabel() }
                .disabled(tools.reading)
              toolButton("rectangle.dashed", label: "Opening", on: pointMode.armed == .opening) { tools.armOpening() }
              toolButton(tools.checking ? "hourglass" : "exclamationmark.magnifyingglass", label: "Gaps") { tools.checkGaps() }
                .disabled(tools.checking)
              if !tools.toMeasure.isEmpty {
                toolButton("checklist", label: "\(tools.toMeasure.count) to do", on: true) { tools.showingToMeasure = true }
              }
              toolButton(showMore ? "chevron.up" : "ellipsis", label: showMore ? "Less" : "More") { showMore.toggle() }
              if showMore {
                toolButton("cube.transparent", label: controller.fineMesh ? "Fine on" : "Fine off", on: controller.fineMesh) { controller.fineMesh.toggle() }
                toolButton("square.and.pencil", label: "Note") { tools.typeNote() }
                toolButton("list.bullet", label: "\(tools.roomNoteCount) saved") { showingNotes = true }
              }
            }
            .padding(.vertical, 6)
            .background(.black.opacity(0.55), in: UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0, bottomTrailingRadius: 16, topTrailingRadius: 16))
            .transition(.move(edge: .leading))
          }
          Button { toolsOpen.toggle(); if !toolsOpen { showMore = false } } label: {
            Image(systemName: toolsOpen ? "chevron.left" : "wrench.and.screwdriver")
              .font(.subheadline.weight(.bold))
              .foregroundStyle(.white)
              .frame(width: 34, height: 48)
              .background(.black.opacity(0.55), in: UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0, bottomTrailingRadius: 12, topTrailingRadius: 12))
          }
          .buttonStyle(.plain)
          .accessibilityLabel(toolsOpen ? "Hide tools" : "Show tools")
          Spacer()
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .ignoresSafeArea(edges: .leading)
        // hold-to-talk, bottom left beside the pause button
        VStack {
          Spacer()
          LabelStrip(labeler: labeler) { LabelAim.now(controller.arSession) }
            .padding(.bottom, 6)
          HStack(spacing: 10) { micButton; LabelButton(labeler: labeler); Spacer() }
            .padding(.leading, 16)
            .padding(.bottom, 14)
        }
        // live tool banners sit just above the bottom bar, clear of the scanning header (which can be tall)
        VStack {
          Spacer()
          if tools.listening || !tools.transcript.isEmpty && pressing {
            Text(tools.transcript.isEmpty ? "Listening… say the measurement" : tools.transcript)
              .font(.headline)
              .padding(12)
              .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
              .foregroundStyle(.white)
              .padding(.top, 6)
              .padding(.horizontal, 12)
          }
          if let live = tools.livePipe {
            HStack(spacing: 10) {
              Image(systemName: "circle.circle").foregroundStyle(.white)
              Text(live).font(.footnote.weight(.semibold).monospacedDigit()).foregroundStyle(.white).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
              Button { tools.cancelPipe() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8)) }
                .accessibilityLabel("Cancel pipe")
            }
            .padding(12)
            .padding(.vertical, -2)
            .background(Color(red: 0.06, green: 0.43, blue: 0.34).opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
            .padding(.top, 6)
            .padding(.horizontal, 12)
          }
          if let live = tools.liveTape {
            HStack(spacing: 10) {
              Image(systemName: "ruler").foregroundStyle(.white)
              Text(live).font(.footnote.weight(.semibold).monospacedDigit()).foregroundStyle(.white).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
              Button { tools.cancelTape() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8)) }
                .accessibilityLabel("Cancel tape")
            }
            .padding(12)
            .padding(.vertical, -2)
            .background(Color.indigo.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
            .padding(.top, 6)
            .padding(.horizontal, 12)
          }
          if let live = tools.liveOpen {
            HStack(spacing: 10) {
              Image(systemName: "rectangle.dashed").foregroundStyle(.white)
              Text(live).font(.footnote.weight(.semibold).monospacedDigit()).foregroundStyle(.white).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
              Button { tools.cancelOpening() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8)) }
                .accessibilityLabel("Cancel opening")
            }
            .padding(12)
            .padding(.vertical, -2)
            .background(Color(red: 0.196, green: 0.341, blue: 0.549).opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
            .padding(.top, 6)
            .padding(.horizontal, 12)
          }
          if let m = tools.message {
            Text(m)
              .font(.footnote.weight(.semibold))
              .padding(10)
              .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
              .foregroundStyle(.white)
              .lineLimit(3)
              .padding(.top, 8)
              .padding(.horizontal, 12)
          }
        }
        .padding(.bottom, 250)
      }
    }
    .animation(.easeInOut(duration: 0.2), value: tools.listening)
    .animation(.easeInOut(duration: 0.2), value: toolsOpen)
    .onAppear {
      let session = controller.arSession
      tools.onVoiceLabel = { [weak labeler] type, tag in labeler?.label(type, tag: tag, aim: LabelAim.now(session), voice: true) }
    }
    .sheet(item: $tools.draft) { draft in
      NoteDraftSheet(draft: draft, context: tools.picks(for: draft.kind), onSave: { tools.saveDraft(text: $0, datumLevel: $1) }, onCancel: { tools.draft = nil })
        .presentationDetents([.medium, .large])
    }
    .sheet(item: $tools.gapReport) { report in
      GapReportSheet(report: report) { tools.gapReport = nil }
        .presentationDetents([.medium, .large])
    }
    .sheet(isPresented: $tools.showingSlope) {
      SlopeMeterSheet(onSave: { deg, text in
        tools.showingSlope = false
        tools.saveSlope(degrees: deg, text: text)
      }, onClose: { tools.showingSlope = false })
      .presentationDetents([.large])
    }
    .sheet(isPresented: $tools.showingToMeasure) {
      ToMeasureSheet(items: tools.toMeasure) { tools.showingToMeasure = false }
        .presentationDetents([.medium, .large])
    }
    .sheet(isPresented: $showingNotes) {
      NotesListSheet(tools: tools, room: controller.rooms.count) { showingNotes = false }
    }
  }

  private var crosshair: some View {
    ZStack {
      Circle().stroke(.white, lineWidth: 2).frame(width: 26, height: 26)
      Circle().fill(.red).frame(width: 5, height: 5)
    }
    .shadow(color: .black.opacity(0.6), radius: 2)
    .allowsHitTesting(false)
  }

  private var micButton: some View {
    VStack(spacing: 3) {
      Image(systemName: tools.listening ? "waveform" : "mic.fill")
        .font(.title3.weight(.semibold))
        .foregroundStyle(.white)
        .frame(width: 52, height: 52)
        .background(tools.listening ? Color.red : Color.red.opacity(0.8), in: Circle())
        .scaleEffect(pressing ? 1.15 : 1)
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { _ in
              if !pressing {
                pressing = true
                tools.startListening()
              }
            }
            .onEnded { _ in
              pressing = false
              tools.stopListening()
            }
        )
    }
    .accessibilityLabel("Voice note: hold and say the measurement")
  }

  private func toolButton(_ symbol: String, label: String, on: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(spacing: 1) {
        Image(systemName: symbol)
          .font(.system(size: 17, weight: .semibold))
          .frame(width: 30, height: 24)
        Text(label).font(.system(size: 8, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
      }
      .foregroundStyle(on ? Color.yellow : .white)
      .frame(width: 54, height: 42)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }
}

private struct NoteDraftSheet: View {
  let draft: FieldTools.Draft
  let context: [String]
  let onSave: (String, Float?) -> Void
  let onCancel: () -> Void
  @State private var text = ""
  @State private var datumLevel = "0"

  var body: some View {
    NavigationStack {
      Form {
        if let jpeg = draft.shot?.jpeg, let image = UIImage(data: jpeg) {
          Section {
            Image(uiImage: image)
              .resizable()
              .scaledToFit()
              .rotationEffect(.degrees(90)) // sensor image → upright
              .frame(maxHeight: 180)
              .frame(maxWidth: .infinity)
          }
          .listRowBackground(Color.white)
        }
        if !context.isEmpty && draft.kind != .label {
          Section(draft.kind == .opening ? "Still to measure (from the walk-around video)" : "From the walk-around video") {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 8) {
                ForEach(context, id: \.self) { name in
                  Button { text = text.hasPrefix(name) ? text : name + ": " + text } label: {
                    Text(name).font(.footnote.weight(.semibold))
                      .padding(.horizontal, 12).padding(.vertical, 7)
                      .foregroundStyle(text.hasPrefix(name) ? Color.white : Fieldwork.navy)
                      .background(text.hasPrefix(name) ? Fieldwork.navy : Fieldwork.navy.opacity(0.08), in: Capsule())
                  }.buttonStyle(.plain)
                }
              }.padding(.vertical, 2)
            }
          }
        }
        Section(draft.kind == .label ? "Text read from the label (edit if needed)" : (draft.kind == .level ? "Level (add what it is: pipe invert, wet well floor…)" : (draft.kind == .tape ? "Tape (add what you measured: flange to flange…)" : (draft.kind == .slope ? "Slope (add what it is: delivery pipe, pump base…)" : (draft.kind == .opening ? "Opening (pick which one above)" : (draft.kind == .pipe ? "Pipe (add what it is: delivery main, suction…; check the material)" : "Note")))))) {
          TextEditor(text: $text)
            .frame(minHeight: 110)
            .font(.body.monospaced())
        }
        if draft.kind == .level && draft.datum && draft.text.hasPrefix("Datum (carried") {
          Section {
            HStack {
              Text("This point vs site datum")
              TextField("0", text: $datumLevel).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
              Text("mm")
            }
          } header: { Text("Carry the site datum") } footer: {
            Text("Aim at a point whose level you know against the site datum (e.g. the same floor = 0, a step down = -150), type it here. Every level in this scan is then against the site datum.")
          }
        }
        Section {
          if draft.shot?.position != nil {
            Label("Pinned where the crosshair pointed", systemImage: "mappin.and.ellipse").foregroundStyle(Fieldwork.green)
          } else {
            Label("No surface under the crosshair: the note is saved with its photo but not pinned", systemImage: "mappin.slash")
              .foregroundStyle(Fieldwork.amber)
          }
        }
        .font(.footnote)
      }
      .clarityScreen()
      .navigationTitle(draft.kind == .label ? "Label" : (draft.kind == .voice ? "Voice note" : (draft.kind == .level ? (draft.datum ? "Set datum" : "Level") : (draft.kind == .tape ? "Tape" : (draft.kind == .slope ? "Slope" : (draft.kind == .opening ? "Opening" : (draft.kind == .pipe ? "Pipe" : "Note")))))))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Discard", role: .destructive, action: onCancel) }
        ToolbarItem(placement: .confirmationAction) {
          Button { onSave(text, Float(datumLevel.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "\u{2212}", with: "-"))) } label: { Text("Save").bold() }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .onAppear { text = draft.text }
    }
  }
}

private struct GapReportSheet: View {
  let report: GapReport
  let onClose: () -> Void

  var body: some View {
    NavigationStack {
      List {
        Section { Text(report.summary).font(.headline).foregroundStyle(Fieldwork.ink) }
        ForEach(report.walls) { wall in
          Section {
            HStack {
              Text(wall.title).font(.subheadline.weight(.semibold))
              Spacer()
              Text("\(wall.percent)%")
                .font(.subheadline.monospacedDigit().weight(.bold))
                .foregroundStyle(wall.percent >= 90 ? Fieldwork.green : (wall.percent >= 60 ? Fieldwork.amber : Fieldwork.red))
            }
            if wall.missing.isEmpty {
              Label("Fully seen", systemImage: "checkmark.circle.fill").foregroundStyle(Fieldwork.green).font(.footnote)
            } else {
              ForEach(wall.missing, id: \.self) { m in
                Label(m, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Fieldwork.amber).font(.footnote)
              }
            }
          }
        }
        if !report.notes.isEmpty {
          Section("Also") {
            ForEach(report.notes, id: \.self) { Text($0).font(.footnote) }
          }
        }
        Section {
          Text("Walls are checked in 30 cm squares against the live LiDAR mesh. Doors and windows are left out. Equipment in front of a wall counts as seen.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      .clarityScreen()
      .navigationTitle("Missed spots")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Keep scanning", action: onClose) } }
    }
  }
}

private struct NotesListSheet: View {
  @ObservedObject var tools: FieldTools
  let room: Int
  let onClose: () -> Void

  var body: some View {
    NavigationStack {
      List {
        let mine = tools.notes.filter { $0.room == room }
        if mine.isEmpty {
          Text("No notes in this area yet. Point the crosshair at something, hold the red mic and say the measurement.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(Array(mine.reversed())) { note in
          VStack(alignment: .leading, spacing: 4) {
            Label(note.kind == .label ? "Label" : (note.kind == .voice ? "Voice" : (note.kind == .level ? "Level" : (note.kind == .tape ? "Tape" : (note.kind == .slope ? "Slope" : (note.kind == .opening ? "Opening" : "Typed"))))),
                  systemImage: note.kind == .label ? "text.viewfinder" : (note.kind == .voice ? "mic.fill" : (note.kind == .level ? "ruler" : (note.kind == .tape ? "point.topleft.down.to.point.bottomright.curvepath" : (note.kind == .slope ? "level" : (note.kind == .opening ? "rectangle.dashed" : (note.kind == .pipe ? "circle.circle" : "square.and.pencil")))))))
              .font(.caption.weight(.bold)).foregroundStyle(.secondary)
            Text(note.text).font(.body)
            if note.position == nil { Text("not pinned").font(.caption2).foregroundStyle(Fieldwork.amber) }
          }
          .swipeActions { Button("Delete", role: .destructive) { tools.delete(note) } }
        }
      }
      .clarityScreen()
      .navigationTitle("Notes in this area")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) } }
    }
  }
}

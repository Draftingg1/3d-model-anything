import AVFoundation
import Network
import SwiftUI
import UIKit

// Clarity Site: "Send to office" (job folder on OneDrive, 2027 layout), the Job Manager import file,
// and equipment suggested from what was said in the walk-around video. (Brendan, 7 Dec 2026)

// MARK: - The office jobs folder (picked once in Files, remembered as a bookmark)

enum OfficeFolder {
  private static let key = "officeJobsRootBookmark"

  static var isSet: Bool { UserDefaults.standard.data(forKey: key) != nil }

  static func remember(_ url: URL) throws {
    let ok = url.startAccessingSecurityScopedResource()
    defer { if ok { url.stopAccessingSecurityScopedResource() } }
    let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    UserDefaults.standard.set(data, forKey: key)
  }

  static func forget() { UserDefaults.standard.removeObject(forKey: key) }

  /// the remembered folder, or nil if it was never picked or can't be found any more
  static func resolve() -> URL? {
    guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
    var stale = false
    guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
    if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
      UserDefaults.standard.set(fresh, forKey: key)
    }
    return url
  }

  static var name: String { resolve()?.lastPathComponent ?? "not picked yet" }
}

// MARK: - Send to office

enum OfficeSender {
  struct Result {
    var jobFolder: String
    var written: [String]
    var skipped: [String]
  }

  static func clean(_ s: String) -> String {
    s.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// "J2611 - PABALLONG": an existing folder whose name starts with the job number, else a new one
  static func jobFolder(root: URL, job: String, siteName: String) throws -> (URL, created: Bool) {
    let fm = FileManager.default
    let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
    let j = job.uppercased()
    if let hit = names.first(where: { n in
      let u = n.uppercased()
      return u == j || u.hasPrefix(j + " ") || u.hasPrefix(j + "-") || u.hasPrefix(j + "_")
    }) {
      return (root.appendingPathComponent(hit, isDirectory: true), false)
    }
    let name = clean(siteName).isEmpty ? j : j + " - " + clean(siteName).uppercased()
    let url = root.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
    return (url, true)
  }

  /// copies a file in; an existing file with the same name is never overwritten (a "(2)" copy is made)
  static func put(_ src: URL, in dir: URL, as name: String) throws -> String {
    let fm = FileManager.default
    var dest = dir.appendingPathComponent(name)
    if fm.fileExists(atPath: dest.path) {
      let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
      var n = 2
      repeat { dest = dir.appendingPathComponent("\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")); n += 1 } while fm.fileExists(atPath: dest.path)
    }
    try fm.copyItem(at: src, to: dest)
    return dest.lastPathComponent
  }

  /// 07 SITE: register PDF, BoQ; 07 SITE\01 SITE PACK: Job Manager import; 02 PHOTOS: site photos; 04 SCANS: whole site zip
  static func send(house: HouseProject, site: SiteFile, levels: [SiteLevel], root: URL) throws -> Result {
    let job = clean(site.jobNumber).uppercased()
    guard !job.isEmpty else { throw SiteError("Fill in the job number (Report tab) first: the app finds the job folder by it.") }
    let access = root.startAccessingSecurityScopedResource()
    defer { if access { root.stopAccessingSecurityScopedResource() } }
    let fm = FileManager.default
    let (jobURL, created) = try jobFolder(root: root, job: job, siteName: site.siteName.isEmpty ? house.name : site.siteName)
    let siteDir = jobURL.appendingPathComponent("07 SITE", isDirectory: true)
    let packDir = siteDir.appendingPathComponent("01 SITE PACK", isDirectory: true)
    let photoDir = siteDir.appendingPathComponent("02 PHOTOS", isDirectory: true)
    let scanDir = siteDir.appendingPathComponent("04 SCANS", isDirectory: true)
    for d in [siteDir, packDir, photoDir, scanDir] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }

    let stamp = Date().formatted(.iso8601.year().month().day())
    var written: [String] = [], skipped: [String] = []
    if created { written.append("New job folder \(jobURL.lastPathComponent)") }

    // register PDF
    if let pdf = SiteReport.pdf(site: site, levels: levels, folder: SiteIO.folder(house.url)) {
      let w = try put(pdf, in: siteDir, as: "\(job) - SITE REGISTER \(stamp).pdf")
      written.append("07 SITE\\" + w)
    } else { skipped.append("Site register PDF couldn't be made") }

    // draft BoQ
    var csv = "Item,Qty,Unit,From\n"
    for r in SiteReport.boq(site) { csv += "\"\(r.item)\",\(r.qty),\(r.unit),\"\(r.source)\"\n" }
    let boq = fm.temporaryDirectory.appendingPathComponent("boq-\(UUID().uuidString).csv")
    try csv.write(to: boq, atomically: true, encoding: .utf8)
    let wBoq = try put(boq, in: siteDir, as: "\(job) - DRAFT BOQ \(stamp).csv")
    written.append("07 SITE\\" + wBoq)

    // Job Manager import
    let jm = fm.temporaryDirectory.appendingPathComponent("jm-\(UUID().uuidString).json")
    try JobManagerExport.json(site: site, house: house).write(to: jm, options: .atomic)
    let wJm = try put(jm, in: packDir, as: "\(job) - Job Manager import.json")
    written.append("07 SITE\\01 SITE PACK\\" + wJm)

    // photos: only ones not there yet (same name = same photo)
    let photos = SiteIO.folder(house.url).appendingPathComponent("photos", isDirectory: true)
    var copied = 0
    for f in (try? fm.contentsOfDirectory(at: photos, includingPropertiesForKeys: nil)) ?? [] where ["jpg", "jpeg", "heic", "png"].contains(f.pathExtension.lowercased()) {
      let dest = photoDir.appendingPathComponent(f.lastPathComponent)
      if !fm.fileExists(atPath: dest.path) { try fm.copyItem(at: f, to: dest); copied += 1 }
    }
    written.append("07 SITE\\02 PHOTOS: \(copied) new photo\(copied == 1 ? "" : "s")")

    // whole site (scans, register, videos) as one zip
    let zip = try FolderZipper.zip(house.url, name: "\(job) site backup \(stamp)")
    let wZip = try put(zip, in: scanDir, as: zip.lastPathComponent)
    written.append("07 SITE\\04 SCANS\\" + wZip)
    FolderZipper.removeArchive(zip)
    SiteBackup.markDone(house)

    return Result(jobFolder: jobURL.lastPathComponent, written: written, skipped: skipped)
  }
}

// MARK: - Job Manager import ("Clarity Claude Import v1")

enum JobManagerExport {
  private struct Job: Encodable { var jobNo: String; var name: String; var client: String; var group: String }
  private struct JMTask: Encodable { var title: String; var priority: String?; var notes: String }
  private struct File: Encodable {
    var format = "Clarity Claude Import v1"
    var job: Job
    var tasks: [JMTask]
    var jointSets: [String] = []
    var drawings: [String] = []
  }

  /// what still has to be filled in for an item (same rules as the Equipment tab)
  static func missing(_ item: EquipmentItem) -> [String] {
    var m: [String] = []
    switch item.kind {
    case .pump:
      if item.value("Make").isEmpty || item.value("Model").isEmpty { m.append("nameplate") }
      if item.value("Suction DN").isEmpty || item.value("Delivery DN").isEmpty { m.append("pipe sizes") }
      if item.value("Plinth (mm)").isEmpty { m.append("plinth size") }
    case .motor:
      if item.value("Power (kW)").isEmpty { m.append("kW") }
    case .valve, .fitting:
      if item.value("DN").isEmpty || item.value("PN").isEmpty { m.append("size") }
    case .pipe, .flowMeter:
      if item.value("DN").isEmpty { m.append("size") }
    default:
      break
    }
    if item.photos.isEmpty { m.append("photo") }
    return m
  }

  static func json(site: SiteFile, house: HouseProject) throws -> Data {
    let name = site.siteName.isEmpty ? house.name : site.siteName
    var tasks: [JMTask] = []

    // quotes: one task per kind of bought item, listing what was recorded (same items counted)
    let quoteKinds: [EquipmentKind] = [.valve, .flowMeter, .fitting, .gauge, .pipe, .pump, .motor, .panel, .generator, .tank, .hoist, .kiosk, .cableTray]
    for k in quoteKinds {
      let items = site.items.filter { $0.kind == k }
      guard !items.isEmpty else { continue }
      var counts: [(String, Int)] = []
      for it in items {
        let d = it.summary.isEmpty ? k.title : it.summary
        if let i = counts.firstIndex(where: { $0.0 == d }) { counts[i].1 += 1 } else { counts.append((d, 1)) }
      }
      let lines = counts.map { "\($0.1) × \($0.0)" }
      tasks.append(JMTask(title: "Get quotes: \(k.plural.lowercased()) (\(items.count))", priority: nil,
                        notes: lines.joined(separator: "\n") + "\nTags: " + items.map(\.tag).joined(separator: ", ")))
    }

    // fix: poor / bad condition, and missing info to confirm
    for it in site.items where it.condition == .poor || it.condition == .fair {
      tasks.append(JMTask(title: "\(it.action.isEmpty ? "Sort out" : it.action) – \(it.tag) (\(it.condition.title.lowercased()))", priority: it.condition == .poor ? "high" : nil,
                        notes: [it.summary, it.problem, it.location].filter { !$0.isEmpty }.joined(separator: "\n")))
    }
    for it in site.items {
      let m = missing(it)
      guard !m.isEmpty else { continue }
      tasks.append(JMTask(title: "Confirm \(m.joined(separator: ", ")) – \(it.tag)", priority: nil,
                        notes: [it.summary, it.location].filter { !$0.isEmpty }.joined(separator: "\n")))
    }

    // drawings
    for t in ["Draw GA from the site scan", "Pipe manufacturing drawings", "Joint set sheets", "Site pack"] {
      tasks.append(JMTask(title: t, priority: nil, notes: "From Clarity Site, \(house.rooms.count) area\(house.rooms.count == 1 ? "" : "s") scanned"))
    }

    let file = File(job: Job(jobNo: site.jobNumber.uppercased(), name: name, client: site.client, group: ""), tasks: tasks)
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    return try e.encode(file)
  }
}

// MARK: - Equipment heard in the walk-around video

struct HeardItem: Identifiable, Hashable {
  var id: String { name.lowercased() }
  let name: String
  /// video it was said in, and seconds into it (nil for videos transcribed before build 15)
  let videoFile: String
  let time: Double?
  var guess: EquipmentKind?
}

enum HeardItems {
  static func guessKind(_ name: String) -> EquipmentKind? {
    let n = name.lowercased()
    func has(_ words: [String]) -> Bool { words.contains { n.contains($0) } }
    if has(["pump"]) { return .pump }
    if has(["valve", "nrv", "non return", "non-return", "gate", "sluice", "butterfly", "knife", "check"]) { return .valve }
    if has(["motor"]) { return .motor }
    if has(["flow meter", "flowmeter", "mag flow", "meter"]) { return .flowMeter }
    if has(["gauge"]) { return .gauge }
    if has(["panel", "mcc", "starter"]) { return .panel }
    if has(["kiosk", " db", "distribution board"]) { return .kiosk }
    if has(["generator", "genset"]) { return .generator }
    if has(["hoist", "crane", "beam", "gantry"]) { return .hoist }
    if has(["cable tray", "wireway"]) { return .cableTray }
    if has(["tank", "reservoir"]) { return .tank }
    if has(["plinth", "sump", "chamber", "wet well"]) { return .civil }
    if has(["pipe", "main", "suction", "delivery", "line", "header", "manifold"]) { return .pipe }
    return nil
  }

  /// names said in the videos that aren't in the register yet (and weren't dismissed)
  static func suggestions(_ site: SiteFile) -> [HeardItem] {
    let known = site.items.flatMap { [$0.tag.lowercased(), $0.location.lowercased()] }.filter { !$0.isEmpty }
    let dismissed = Set((site.heardDismissed ?? []).map { $0.lowercased() })
    var seen = Set<String>()
    var out: [HeardItem] = []
    for v in site.videos {
      var said: [(String, Double?)] = []
      if let lines = v.lines {
        for l in lines { for n in WalkTranscriber.names(from: l.text) { said.append((n, l.t)) } }
      }
      if said.isEmpty { said = v.names.map { ($0, nil) } }
      for (n, t) in said {
        let k = n.lowercased()
        guard !seen.contains(k), !dismissed.contains(k), !known.contains(where: { $0 == k || k.contains($0) && $0.count >= 4 }) else { continue }
        seen.insert(k)
        out.append(HeardItem(name: n, videoFile: v.file, time: t, guess: guessKind(n)))
      }
    }
    return out
  }

  /// frame of the video at the moment the name was said
  static func frame(_ url: URL, at t: Double) async -> UIImage? {
    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
    guard let r = try? await gen.image(at: CMTime(seconds: max(0, t), preferredTimescale: 600)) else { return nil }
    return UIImage(cgImage: r.image)
  }

  /// "P-01", "P1", "V 3" at the start of a name → a tag like "P-01" (only when it fits the kind's prefix)
  static func tag(in name: String, kind: EquipmentKind) -> String? {
    guard let m = name.range(of: "^([A-Za-z]{1,2})[- ]?(\\d{1,3})\\b", options: .regularExpression) else { return nil }
    let s = String(name[m])
    let letters = s.prefix { $0.isLetter }.uppercased()
    let digits = s.filter(\.isNumber)
    guard letters == kind.prefix.uppercased(), let n = Int(digits) else { return nil }
    return String(format: "%@-%02d", kind.prefix, n)
  }
}

// MARK: - Offline-safe send: sites waiting for the office folder (build 30)

/// Sites whose Send to office failed (no signal, OneDrive not reachable) wait here and are sent again
/// on their own when the phone has a connection and the app is open. The send always uses the site as
/// it is at that moment, so anything added after tapping Send goes too.
@MainActor
final class OfficeQueue: ObservableObject {
  static let shared = OfficeQueue()

  struct Entry: Codable, Equatable {
    var house: String
    var name: String
    var queuedAt: Date
    var tries: Int = 0
    var lastTry: Date?
    var lastError: String?
  }

  @Published private(set) var entries: [Entry] = []
  @Published private(set) var sending: String?
  /// house id → when it last reached the office folder
  @Published private(set) var sent: [String: Date] = [:]
  @Published private(set) var online = true
  /// short message after a queued site was sent on its own
  @Published var lastNews: String?

  private let key = "officeQueue", sentKey = "officeSent"
  private let monitor = NWPathMonitor()
  private var started = false

  private init() {
    if let d = UserDefaults.standard.data(forKey: key), let e = try? JSONDecoder().decode([Entry].self, from: d) { entries = e }
    if let d = UserDefaults.standard.data(forKey: sentKey), let s = try? JSONDecoder().decode([String: Date].self, from: d) { sent = s }
  }

  /// call once (home screen); watches the connection and the app coming back to the front
  func start() {
    guard !started else { return }
    started = true
    monitor.pathUpdateHandler = { path in
      let ok = path.status == .satisfied
      Task { @MainActor in
        let was = OfficeQueue.shared.online
        OfficeQueue.shared.online = ok
        if ok && !was { OfficeQueue.shared.retryAll(force: true) }
      }
    }
    monitor.start(queue: DispatchQueue(label: "office-queue-network"))
    NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
      Task { @MainActor in OfficeQueue.shared.retryAll(force: true) }
    }
    retryAll()
  }

  func entry(_ house: String) -> Entry? { entries.first { $0.house == house } }

  func enqueue(_ house: HouseProject, error: String?) {
    var e = entry(house.id) ?? Entry(house: house.id, name: house.name, queuedAt: Date())
    e.tries += 1
    e.lastTry = Date()
    e.lastError = error
    entries.removeAll { $0.house == house.id }
    entries.append(e)
    save()
  }

  func cancel(_ house: String) {
    entries.removeAll { $0.house == house }
    save()
  }

  func markSent(_ house: String) {
    sent[house] = Date()
    entries.removeAll { $0.house == house }
    save()
  }

  /// sends every waiting site, one after the other
  func retryAll(force: Bool = false) {
    guard sending == nil, online, OfficeFolder.isSet else { return }
    // don't hammer a folder that keeps failing: wait longer after each try (30 s, 60 s … max 10 min)
    guard let next = entries.first(where: { e in
      guard !force, let last = e.lastTry else { return true }
      return Date().timeIntervalSince(last) > min(600, Double(e.tries) * 30)
    }) else { return }
    sendNow(next.house)
  }

  /// sends one site now; queues it again if it fails
  func sendNow(_ id: String, done: ((Result<OfficeSender.Result, Error>) -> Void)? = nil) {
    guard sending == nil else {
      done?(.failure(SiteError("Another site is being sent right now. Try again in a minute.")))
      return
    }
    let url = HouseProject.root.appendingPathComponent(id, isDirectory: true)
    guard let house = try? HouseProject.load(url: url) else { cancel(id); return } // site deleted
    guard let root = OfficeFolder.resolve() else {
      enqueue(house, error: "Office folder not picked")
      done?(.failure(SiteError("Pick the office folder first (Report tab).")))
      return
    }
    sending = id
    Task {
      let r = await Task.detached(priority: .utility) { () -> Result<OfficeSender.Result, Error> in
        let site = SiteIO.load(house.url)
        let levels = SiteLevels.all(house)
        return Result { try OfficeSender.send(house: house, site: site, levels: levels, root: root) }
      }.value
      sending = nil
      switch r {
      case .success(let res):
        let wasQueued = entry(id) != nil
        markSent(id)
        if wasQueued && done == nil { lastNews = "\(house.name) was sent to \(res.jobFolder)." }
      case .failure(let e):
        enqueue(house, error: e.localizedDescription)
      }
      done?(r)
      if case .success = r { retryAll(force: true) }
    }
  }

  private func save() {
    if let d = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(d, forKey: key) }
    if let d = try? JSONEncoder().encode(sent) { UserDefaults.standard.set(d, forKey: sentKey) }
  }
}

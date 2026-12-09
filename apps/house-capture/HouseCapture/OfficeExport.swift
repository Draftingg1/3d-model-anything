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
  static func jobFolder(root: OfficeDir, job: String, siteName: String) async throws -> (OfficeDir, name: String, created: Bool) {
    let j = job.uppercased()
    if let hit = try await OfficeIO.list(root).first(where: { e in
      let u = e.name.uppercased()
      return e.isFolder && (u == j || u.hasPrefix(j + " ") || u.hasPrefix(j + "-") || u.hasPrefix(j + "_"))
    }), let d = hit.dir {
      return (d, hit.name, false)
    }
    let (d, name) = try await OfficeJobs.create(root: root, job: j, name: siteName)
    return (d, name, true)
  }

  /// 07 SITE: register PDF, BoQ; 07 SITE\01 SITE PACK: Job Manager import; 02 PHOTOS: site photos; 04 SCANS: whole site zip
  /// what goes: the small files (register, BoQ, Job Manager file, photos, sketches) and/or the big scan zip
  struct Parts: OptionSet, Codable {
    let rawValue: Int
    static let small = Parts(rawValue: 1)
    static let scans = Parts(rawValue: 2)
    static let all: Parts = [.small, .scans]
  }

  static func send(house: HouseProject, site: SiteFile, levels: [SiteLevel], root: OfficeDir, parts: Parts = .all) async throws -> Result {
    let job = clean(site.jobNumber).uppercased()
    guard !job.isEmpty else { throw SiteError("Fill in the job number (Report tab) first: the app finds the job folder by it.") }
    let access = root.beginAccess()
    defer { root.endAccess(access) }
    let fm = FileManager.default
    let (jobDir, jobName, created) = try await jobFolder(root: root, job: job, siteName: site.siteName.isEmpty ? house.name : site.siteName)
    let siteDir = try await OfficeIO.ensure("07 SITE", in: jobDir)

    let stamp = Date().formatted(.iso8601.year().month().day())
    var written: [String] = [], skipped: [String] = []
    if created { written.append("New job folder \(jobName)") }
    if root.isCloud { written.append("Company OneDrive") }

    if parts.contains(.small) {
    // register PDF
    let packDir = try await OfficeIO.ensure("01 SITE PACK", in: siteDir)
    let photoDir = try await OfficeIO.ensure("02 PHOTOS", in: siteDir)
    let sketchDir = try await OfficeIO.ensure("05 SKETCHES", in: siteDir)
    if let pdf = SiteReport.pdf(site: site, levels: levels, folder: SiteIO.folder(house.url)) {
      let w = try await OfficeIO.put(pdf, in: siteDir, as: "\(job) - SITE REGISTER \(stamp).pdf", rename: true) ?? ""
      written.append("07 SITE\\" + w)
    } else { skipped.append("Site register PDF couldn't be made") }

    // draft BoQ
    var csv = "Item,Qty,Unit,From\n"
    for r in SiteReport.boq(site) { csv += "\"\(r.item)\",\(r.qty),\(r.unit),\"\(r.source)\"\n" }
    let boq = fm.temporaryDirectory.appendingPathComponent("boq-\(UUID().uuidString).csv")
    try csv.write(to: boq, atomically: true, encoding: .utf8)
    let wBoq = try await OfficeIO.put(boq, in: siteDir, as: "\(job) - DRAFT BOQ \(stamp).csv", rename: true) ?? ""
    written.append("07 SITE\\" + wBoq)

    // readings (build 39): one CSV of every reading set so far
    if let rcsv = Readings.csv(site) {
      let rf = fm.temporaryDirectory.appendingPathComponent("readings-\(UUID().uuidString).csv")
      try rcsv.write(to: rf, atomically: true, encoding: .utf8)
      let wR = try await OfficeIO.put(rf, in: siteDir, as: "\(job) - READINGS \(stamp).csv", rename: true) ?? ""
      written.append("07 SITE\\" + wR)
    }

    // Job Manager import
    let jm = fm.temporaryDirectory.appendingPathComponent("jm-\(UUID().uuidString).json")
    try JobManagerExport.json(site: site, house: house).write(to: jm, options: .atomic)
    let wJm = try await OfficeIO.put(jm, in: packDir, as: "\(job) - Job Manager import.json", rename: true) ?? ""
    written.append("07 SITE\\01 SITE PACK\\" + wJm)

    // photos: only ones not there yet (same name = same photo)
    let photos = SiteIO.folder(house.url).appendingPathComponent("photos", isDirectory: true)
    var copied = 0
    let havePhotos = try await OfficeIO.names(photoDir)
    for f in (try? fm.contentsOfDirectory(at: photos, includingPropertiesForKeys: nil)) ?? [] where ["jpg", "jpeg", "heic", "png"].contains(f.pathExtension.lowercased()) {
      if havePhotos.contains(f.lastPathComponent.lowercased()) { continue }
      if try await OfficeIO.put(f, in: photoDir, as: f.lastPathComponent, rename: false) != nil { copied += 1 }
    }
    written.append("07 SITE\\02 PHOTOS: \(copied) new photo\(copied == 1 ? "" : "s")")

    // site sketches: "J2701 - Pump room plan.pdf"; one that's already there (same name) is left alone
    var sk = 0
    let haveSketches = try await OfficeIO.names(sketchDir)
    for k in site.sketches ?? [] where SiteIO.isSafeSketch(k.file) {
      let src = SiteIO.folder(house.url).appendingPathComponent(k.file)
      guard fm.fileExists(atPath: src.path) else { continue }
      let name = "\(job) - \(clean(k.title)).pdf"
      if haveSketches.contains(name.lowercased()) { continue }
      if try await OfficeIO.put(src, in: sketchDir, as: name, rename: false) != nil { sk += 1 }
    }
    if !(site.sketches ?? []).isEmpty { written.append("07 SITE\\05 SKETCHES: \(sk) new sketch\(sk == 1 ? "" : "es")") }
    }

    if parts.contains(.scans) {
    // whole site (scans, register, videos) as one zip
    let scanDir = try await OfficeIO.ensure("04 SCANS", in: siteDir)
    let zip = try FolderZipper.zip(house.url, name: "\(job) site backup \(stamp)")
    defer { FolderZipper.removeArchive(zip) }
    let wZip = try await OfficeIO.put(zip, in: scanDir, as: zip.lastPathComponent, rename: true) ?? zip.lastPathComponent
    written.append("07 SITE\\04 SCANS\\" + wZip)
    // the same zip for the civils side (labels, tape and still-needed list ride inside it)
    do {
      let civDir = try await OfficeIO.ensure("06 CIVILS", in: siteDir)
      // build 42: sent once (04 SCANS); OneDrive copies it here itself, so nothing goes up twice
      let wCiv = try await OfficeIO.copy(wZip, from: scanDir, to: civDir)
      written.append("07 SITE\\06 CIVILS\\" + wCiv)
    } catch {
      skipped.append("07 SITE\\06 CIVILS zip failed: \(error.localizedDescription). Send again to retry.")
    }
    SiteBackup.markDone(house)
    } else {
      written.append("07 SITE\\04 SCANS: the scan zip waits for WiFi")
    }

    return Result(jobFolder: jobName, written: written, skipped: skipped)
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
    /// OfficeSender.Parts still to send (nil = everything, from build 30)
    var parts: Int? = nil
    var want: OfficeSender.Parts { OfficeSender.Parts(rawValue: parts ?? 3) }
    var onlyScans: Bool { want == .scans }
  }

  @Published private(set) var entries: [Entry] = []
  @Published private(set) var sending: String?
  /// house id → when it last reached the office folder
  @Published private(set) var sent: [String: Date] = [:]
  @Published private(set) var online = true
  /// WiFi (or any connection that isn't mobile data): the scan zip only goes then
  @Published private(set) var wifi = true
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
      let wf = ok && !path.isExpensive && !path.isConstrained && !path.usesInterfaceType(.cellular)
      Task { @MainActor in
        let q = OfficeQueue.shared
        let was = q.online, wasWifi = q.wifi
        q.online = ok
        q.wifi = wf
        if (ok && !was) || (wf && !wasWifi) { q.retryAll(force: true) }
      }
    }
    monitor.start(queue: DispatchQueue(label: "office-queue-network"))
    NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
      Task { @MainActor in OfficeQueue.shared.retryAll(force: true) }
    }
    retryAll()
  }

  func entry(_ house: String) -> Entry? { entries.first { $0.house == house } }

  func enqueue(_ house: HouseProject, error: String?, parts: OfficeSender.Parts = .all, countTry: Bool = true) {
    var e = entry(house.id) ?? Entry(house: house.id, name: house.name, queuedAt: Date())
    e.parts = parts.rawValue
    if countTry { e.tries += 1; e.lastTry = Date() }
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
    guard sending == nil, online, OfficeTarget.isSet else { return }
    // don't hammer a folder that keeps failing: wait longer after each try (30 s, 60 s … max 10 min)
    guard let next = entries.first(where: { e in
      if e.onlyScans && !wifi { return false } // the scan zip waits for WiFi
      guard !force, let last = e.lastTry else { return true }
      return Date().timeIntervalSince(last) > min(600, Double(e.tries) * 30)
    }) else { return }
    sendNow(next.house, want: next.want)
  }

  /// sends one site now; queues it again if it fails
  func sendNow(_ id: String, want: OfficeSender.Parts = .all, done: ((Result<OfficeSender.Result, Error>) -> Void)? = nil) {
    guard sending == nil else {
      done?(.failure(SiteError("Another site is being sent right now. Try again in a minute.")))
      return
    }
    let url = HouseProject.root.appendingPathComponent(id, isDirectory: true)
    guard let house = try? HouseProject.load(url: url) else { cancel(id); return } // site deleted
    guard let root = OfficeTarget.current() else {
      enqueue(house, error: "Office folder not picked")
      done?(.failure(SiteError("Pick the office folder first (Report tab).")))
      return
    }
    // the scan zip only on WiFi; the small files on any connection
    let now = wifi ? want : want.subtracting(.scans)
    let later = want.subtracting(now)
    if now.isEmpty {
      enqueue(house, error: nil, parts: later, countTry: false)
      done?(.success(OfficeSender.Result(jobFolder: "", written: ["The scan zip waits for WiFi"], skipped: [])))
      return
    }
    sending = id
    Task {
      let r = await Task.detached(priority: .utility) { () async -> Result<OfficeSender.Result, Error> in
        let site = SiteIO.load(house.url)
        let levels = SiteLevels.all(house)
        do { return .success(try await OfficeSender.send(house: house, site: site, levels: levels, root: root, parts: now)) }
        catch { return .failure(error) }
      }.value
      sending = nil
      switch r {
      case .success(let res):
        let wasQueued = entry(id) != nil
        if later.isEmpty {
          markSent(id)
        } else {
          sent[id] = Date()
          enqueue(house, error: nil, parts: later, countTry: false)
        }
        if wasQueued && done == nil { lastNews = "\(house.name) was sent to \(res.jobFolder)." }
      case .failure(let e):
        enqueue(house, error: e.localizedDescription, parts: want)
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


// MARK: - Jobs on OneDrive (the office jobs folder): pick one, or make a new one (2027 layout)

enum OfficeJobs {
  struct Folder: Identifiable, Hashable {
    var id: String { name }
    let name: String
    /// "J2701"
    let job: String
    /// "MAP – PABALLONG" (after the job number)
    let title: String
    let modified: Date?
    let hasSite: Bool
  }

  /// the 2027 layout (claude/job-folder-layout-2027.md) + 07 SITE\04 SCANS and 05 SKETCHES for Clarity Site
  static let layout = [
    "00 ADMIN",
    "01 QUOTES/01 FROM SUPPLIERS", "01 QUOTES/02 TO CLIENT",
    "02 DATA SHEETS/01 VALVES", "02 DATA SHEETS/02 PUMPS", "02 DATA SHEETS/03 INSTRUMENTS", "02 DATA SHEETS/04 CHLORINE & DOSING", "02 DATA SHEETS/05 ELECTRICAL & PANELS", "02 DATA SHEETS/06 OTHER",
    "03 DRAWINGS/01 GA", "03 DRAWINGS/02 PIPE MANUFACTURING", "03 DRAWINGS/03 SHEET METAL/DXF", "03 DRAWINGS/04 JOINT SETS",
    "04 MODEL/INVENTOR", "04 MODEL/STEP",
    "05 ISSUED/CURRENT/01 GA", "05 ISSUED/CURRENT/02 MANUFACTURING", "05 ISSUED/CURRENT/03 JOINT SETS", "05 ISSUED/SUPERSEDED",
    "06 LISTS",
    "07 SITE/01 SITE PACK", "07 SITE/02 PHOTOS", "07 SITE/03 AS-BUILT MARK-UPS", "07 SITE/04 SCANS", "07 SITE/05 SKETCHES", "07 SITE/06 CIVILS",
    "99 ARCHIVE",
  ]

  static func jobNumber(_ folderName: String) -> String? {
    guard let r = folderName.range(of: "^[Jj]\\d{3,5}", options: .regularExpression) else { return nil }
    return folderName[r].uppercased()
  }

  /// job folders in the picked office folder (Files folder or OneDrive), newest job number first
  static func list(root: OfficeDir) async throws -> [Folder] {
    let access = root.beginAccess()
    defer { root.endAccess(access) }
    var out: [Folder] = []
    for e in try await OfficeIO.list(root) where e.isFolder {
      let name = e.name
      guard let job = jobNumber(name) else { continue }
      var title = String(name.dropFirst(job.count)).trimmingCharacters(in: .whitespaces)
      if title.hasPrefix("-") || title.hasPrefix("_") { title = String(title.dropFirst()).trimmingCharacters(in: .whitespaces) }
      var hasSite = false
      if case .local(let u)? = e.dir {
        hasSite = ((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []).contains { $0.uppercased().hasPrefix("07") }
      }
      out.append(Folder(name: name, job: job, title: title, modified: e.modified, hasSite: hasSite))
    }
    return out.sorted { $0.job.localizedStandardCompare($1.job) == .orderedDescending }
  }

  /// next free number for this year: J27xx in 2027 (based on the folders that are there)
  static func nextNumber(_ list: [Folder], year: Int = Calendar.current.component(.year, from: Date())) -> String {
    let yy = String(format: "%02d", year % 100)
    let used = list.compactMap { f -> Int? in
      let d = f.job.dropFirst()
      guard d.hasPrefix(yy), let n = Int(d.dropFirst(2)) else { return nil }
      return n
    }
    return "J" + yy + String(format: "%02d", (used.max() ?? 0) + 1)
  }

  /// "J2701 - PROJECT NAME" with every 2027 sub-folder; an existing folder is reused, nothing is overwritten
  @discardableResult
  static func create(root: OfficeDir, job: String, name: String) async throws -> (OfficeDir, String) {
    let access = root.beginAccess()
    defer { root.endAccess(access) }
    let j = OfficeSender.clean(job).uppercased()
    guard jobNumber(j) != nil else { throw SiteError("The job number should look like J2701.") }
    let n = OfficeSender.clean(name).uppercased()
    let folderName = n.isEmpty ? j : "\(j) - \(n)"
    let folder = try await OfficeIO.ensure(folderName, in: root)
    // folder by folder, each parent made once
    var made: [String: OfficeDir] = ["": folder]
    for d in layout {
      var path = ""
      for part in d.split(separator: "/") {
        let next = path.isEmpty ? String(part) : path + "/" + part
        if made[next] == nil, let parent = made[path] { made[next] = try await OfficeIO.ensure(String(part), in: parent) }
        path = next
      }
    }
    let t = """
    \(folderName) – made by Clarity Site on \(Date().formatted(date: .abbreviated, time: .omitted))

    2027 job folder layout:
    00 ADMIN · 01 QUOTES (01 FROM SUPPLIERS, 02 TO CLIENT) · 02 DATA SHEETS · 03 DRAWINGS (01 GA, 02 PIPE MANUFACTURING, 03 SHEET METAL\\DXF, 04 JOINT SETS)
    04 MODEL (INVENTOR, STEP) · 05 ISSUED (CURRENT, SUPERSEDED) · 06 LISTS
    07 SITE: 01 SITE PACK, 02 PHOTOS, 03 AS-BUILT MARK-UPS, 04 SCANS (site zip from the phone), 05 SKETCHES (scanned site sketches), 06 CIVILS (site zip with labels and tape)
    99 ARCHIVE
    """
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("how-\(UUID().uuidString).txt")
    if (try? t.write(to: tmp, atomically: true, encoding: .utf8)) != nil {
      _ = try? await OfficeIO.put(tmp, in: folder, as: "_HOW THIS FOLDER WORKS.txt", rename: false)
      try? FileManager.default.removeItem(at: tmp)
    }
    return (folder, folderName)
  }
}

/// pick an existing job folder on OneDrive, or make a new one
struct OfficeJobPicker: View {
  @ObservedObject var store: SiteStore
  let houseName: String
  @Environment(\.dismiss) private var dismiss
  @State private var list: [OfficeJobs.Folder] = []
  @State private var loading = true
  @State private var query = ""
  @State private var making = false
  @State private var newJob = ""
  @State private var newName = ""
  @State private var error: String?
  @State private var working = false

  var body: some View {
    NavigationStack {
      List {
        if working { Section { HStack { ProgressView(); Text("Making the job folders…").padding(.leading, 6) } } }
        if making {
          Section {
            TextField("Job number", text: $newJob).textInputAutocapitalization(.characters).font(.body.monospaced().weight(.bold))
            TextField("Project name (e.g. MAP – Paballong)", text: $newName).textInputAutocapitalization(.characters)
            Button { create() } label: { Label("Make the job folder", systemImage: "folder.badge.plus").font(.headline) }
              .disabled(working || OfficeJobs.jobNumber(newJob.trimmingCharacters(in: .whitespaces)) == nil || newName.trimmingCharacters(in: .whitespaces).isEmpty)
          } header: { Text("New job") } footer: {
            Text("Makes \u{201C}\(newJob.uppercased()) - \(newName.uppercased())\u{201D} with the 2027 folders (00 ADMIN … 07 SITE with 04 SCANS and 05 SKETCHES). An existing folder is never changed.")
          }
        } else {
          Section {
            Button { newJob = OfficeJobs.nextNumber(list); newName = store.site.siteName.isEmpty ? houseName : store.site.siteName; making = true } label: {
              Label("New job…", systemImage: "folder.badge.plus").font(.headline)
            }
          }
        }
        if let error { Section { Text(error).foregroundStyle(Fieldwork.red).font(.footnote) } }
        Section {
          if loading { HStack { ProgressView(); Text("Reading the office folder…").padding(.leading, 6) } }
          else if shown.isEmpty { Text(list.isEmpty ? "No job folders (J####…) in \(OfficeTarget.name)." : "No match.").foregroundStyle(Fieldwork.secondary) }
          ForEach(shown) { f in
            Button { pick(f) } label: {
              HStack(spacing: 10) {
                Text(f.job).font(.subheadline.monospaced().weight(.bold)).foregroundStyle(Fieldwork.navy).frame(width: 64, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                  Text(f.title.isEmpty ? f.name : f.title).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink).lineLimit(1)
                  Text((f.hasSite ? "Has 07 SITE · " : "") + (f.modified.map { "changed " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""))
                    .font(.caption).foregroundStyle(Fieldwork.secondary)
                }
                Spacer()
                if store.site.jobNumber.uppercased() == f.job { Image(systemName: "checkmark.circle.fill").foregroundStyle(Fieldwork.green) }
              }
            }
          }
        } header: { Text("Jobs in \(OfficeTarget.name)") }
      }
      .searchable(text: $query, prompt: "Job number or name")
      .clarityScreen()
      .navigationTitle("Job on OneDrive")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
      .task { await load() }
    }
  }

  private var shown: [OfficeJobs.Folder] {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    return q.isEmpty ? list : list.filter { $0.name.lowercased().contains(q) }
  }

  private func load() async {
    guard let root = OfficeTarget.current() else { error = "Pick the office folder first (Report tab)."; loading = false; return }
    do { list = try await OfficeJobs.list(root: root) } catch { self.error = error.localizedDescription }
    loading = false
  }

  private func pick(_ f: OfficeJobs.Folder) {
    store.site.jobNumber = f.job
    if store.site.siteName.isEmpty && !f.title.isEmpty { store.site.siteName = f.title }
    store.save()
    dismiss()
  }

  private func create() {
    guard let root = OfficeTarget.current() else { error = "Pick the office folder first (Report tab)."; return }
    let job = newJob.trimmingCharacters(in: .whitespaces).uppercased()
    if let clash = list.first(where: { $0.job == job }) { error = "\(job) is already used: \(clash.name). Pick it below, or use another number."; return }
    working = true
    Task {
      defer { working = false }
      do {
        _ = try await OfficeJobs.create(root: root, job: job, name: newName)
        store.site.jobNumber = job
        if store.site.siteName.isEmpty { store.site.siteName = newName.uppercased() }
        store.save()
        dismiss()
      } catch { self.error = error.localizedDescription }
    }
  }
}

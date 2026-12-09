//
//  OneDrive.swift
//  Send to office straight into the company OneDrive (Microsoft 365), without the Files app.
//
//  • Microsoft sign-in: the standard browser sign-in (ASWebAuthenticationSession) with PKCE, no SDK.
//    App registration "Clarity Site" in Clarity's Entra ID (single tenant, public client, iOS platform
//    with redirect msauth.<bundle id>://auth). Delegated: User.Read, Files.ReadWrite, offline_access.
//    Only the refresh token is kept, in the Keychain on this device.
//  • Microsoft Graph: list folders, make folders, upload files (small: one PUT, big: upload session in parts).
//    Shortcuts to shared folders ("Add shortcut to My files") are followed.
//  • OfficeDir / OfficeIO: one set of folder operations for both a Files-app folder and a OneDrive folder,
//    so Send to office and the job picker work the same either way.
//

import AuthenticationServices
import CryptoKit
import Foundation
import Security
import SwiftUI
import UIKit

// MARK: - Microsoft account

enum MSAccount {
  static let clientID = "747311ae-bac7-425b-b458-ada627d81e24"
  static let tenantID = "b032324e-34f9-4d7a-a531-99651fea4b4c"
  static let scopes = "offline_access User.Read Files.ReadWrite"
  static var scheme: String { "msauth." + (Bundle.main.bundleIdentifier ?? "com.clarity.housecapture") }
  static var redirect: String { scheme + "://auth" }
  static var authority: String { "https://login.microsoftonline.com/\(tenantID)/oauth2/v2.0" }

  private static let userKey = "msAccountUser"
  /// "brendan@claritygroupsa.co.za" once signed in
  static var user: String? { UserDefaults.standard.string(forKey: userKey) }
  static var signedIn: Bool { Keychain.read("refresh") != nil }

  private static var holding: ASWebAuthenticationSession?

  /// browser sign-in, then keeps the refresh token
  @MainActor static func signIn() async throws {
    let verifier = randomURLSafe(48)
    let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
    let state = UUID().uuidString
    var c = URLComponents(string: authority + "/authorize")!
    c.queryItems = [
      .init(name: "client_id", value: clientID),
      .init(name: "response_type", value: "code"),
      .init(name: "redirect_uri", value: redirect),
      .init(name: "response_mode", value: "query"),
      .init(name: "scope", value: scopes),
      .init(name: "state", value: state),
      .init(name: "code_challenge", value: challenge),
      .init(name: "code_challenge_method", value: "S256"),
      .init(name: "prompt", value: "select_account"),
    ]
    AuthAnchor.shared.prepare()
    let back: URL = try await withCheckedThrowingContinuation { cont in
      let s = ASWebAuthenticationSession(url: c.url!, callbackURLScheme: scheme) { url, error in
        if let url { cont.resume(returning: url) }
        else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin { cont.resume(throwing: SiteError("Sign-in was cancelled.")) }
        else { cont.resume(throwing: error ?? SiteError("Sign-in didn't finish.")) }
      }
      s.presentationContextProvider = AuthAnchor.shared
      s.prefersEphemeralWebBrowserSession = false
      holding = s
      if !s.start() { cont.resume(throwing: SiteError("The Microsoft sign-in page couldn't open.")) }
    }
    holding = nil
    let q = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func v(_ n: String) -> String? { q.first { $0.name == n }?.value }
    if let e = v("error") {
      let d = v("error_description") ?? e
      if d.contains("AADSTS65001") || d.lowercased().contains("consent") {
        throw SiteError("Microsoft says the Clarity Site app needs approval. Ask the Microsoft 365 admin to open Entra › App registrations › Clarity Site › API permissions › Grant admin consent.\n\n" + d)
      }
      throw SiteError("Microsoft sign-in: " + d)
    }
    guard v("state") == state, let code = v("code") else { throw SiteError("Microsoft sign-in came back without a code. Try again.") }
    try await MSTokens.shared.redeem(code: code, verifier: verifier)
    if let me = try? await Graph.json("GET", "/me?$select=userPrincipalName,mail,displayName"),
       let u = (me["userPrincipalName"] as? String) ?? (me["mail"] as? String) {
      UserDefaults.standard.set(u, forKey: userKey)
    }
  }

  static func signOut() {
    Keychain.delete("refresh")
    UserDefaults.standard.removeObject(forKey: userKey)
    OneDriveRoot.ref = nil
    Task { await MSTokens.shared.clear() }
  }

  static func randomURLSafe(_ bytes: Int) -> String {
    var b = [UInt8](repeating: 0, count: bytes)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
    return Data(b).base64URL
  }
}

final class AuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
  static let shared = AuthAnchor()
  /// set on the main actor just before the sign-in starts
  var window: UIWindow?
  @MainActor func prepare() {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first ?? UIWindow()
  }
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window! }
}

extension Data {
  var base64URL: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
}

/// refresh token in the Keychain (this device only, readable after the first unlock so queued sends work)
enum Keychain {
  private static let service = "ClaritySite.Microsoft"
  static func read(_ key: String) -> String? {
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                            kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var out: AnyObject?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
    return String(data: d, encoding: .utf8)
  }
  static func write(_ key: String, _ value: String) {
    delete(key)
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                            kSecAttrAccount as String: key, kSecValueData as String: Data(value.utf8),
                            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    SecItemAdd(q as CFDictionary, nil)
  }
  static func delete(_ key: String) {
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    SecItemDelete(q as CFDictionary)
  }
}

actor MSTokens {
  static let shared = MSTokens()
  private var access: String?
  private var expires = Date.distantPast

  func clear() { access = nil; expires = .distantPast }

  func redeem(code: String, verifier: String) async throws {
    try await post(["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": MSAccount.redirect])
  }

  /// a valid access token (refreshed when it has less than 2 minutes left)
  func token() async throws -> String {
    if let access, expires.timeIntervalSinceNow > 120 { return access }
    guard let rt = Keychain.read("refresh") else { throw SiteError("Sign in with Microsoft first (Report tab › Office).") }
    try await post(["grant_type": "refresh_token", "refresh_token": rt])
    guard let access else { throw SiteError("Microsoft didn't give a token. Sign in again (Report tab › Office).") }
    return access
  }

  private func post(_ fields: [String: String]) async throws {
    var all = fields
    all["client_id"] = MSAccount.clientID
    all["scope"] = MSAccount.scopes
    var r = URLRequest(url: URL(string: MSAccount.authority + "/token")!)
    r.httpMethod = "POST"
    r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    r.httpBody = all.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").data(using: .utf8)
    let (data, resp) = try await URLSession.shared.data(for: r)
    let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    guard (resp as? HTTPURLResponse)?.statusCode == 200, let at = j["access_token"] as? String else {
      let d = (j["error_description"] as? String) ?? (j["error"] as? String) ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
      if (j["error"] as? String) == "invalid_grant" { Keychain.delete("refresh"); access = nil }
      throw SiteError("Microsoft sign-in: " + d.components(separatedBy: "\r\n").first!)
    }
    access = at
    expires = Date().addingTimeInterval(TimeInterval((j["expires_in"] as? Int) ?? 3600))
    if let rt = j["refresh_token"] as? String { Keychain.write("refresh", rt) }
  }
}

// MARK: - Microsoft Graph (OneDrive)

/// a OneDrive folder: drive nil = the user's own OneDrive
struct DriveRef: Codable, Hashable {
  var drive: String?
  var id: String
  var name: String
  /// "1-CLARITY › 1 - JOBS 2027"
  var path: String

  static let root = DriveRef(drive: nil, id: "root", name: "OneDrive", path: "OneDrive")
  var api: String { drive.map { "/drives/\($0)/items/\(id)" } ?? "/me/drive/items/\(id)" }
}

enum OneDriveRoot {
  private static let key = "officeOneDriveRoot"
  /// the OneDrive folder that holds the job folders (e.g. 1-CLARITY › 1 - JOBS 2027)
  static var ref: DriveRef? {
    get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(DriveRef.self, from: $0) } }
    set {
      if let newValue, let d = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(d, forKey: key) }
      else { UserDefaults.standard.removeObject(forKey: key) }
    }
  }
}

enum Graph {
  static let base = "https://graph.microsoft.com/v1.0"

  struct Item {
    let id: String
    let name: String
    let isFolder: Bool
    let modified: Date?
    /// for a folder: where its children are (follows shortcuts to shared folders)
    let ref: (drive: String?, id: String)
  }

  static func request(_ method: String, _ path: String, body: Data? = nil, type: String = "application/json") async throws -> (Data, Int) {
    var r = URLRequest(url: URL(string: path.hasPrefix("https://") ? path : base + path)!)
    r.httpMethod = method
    r.timeoutInterval = 120
    let token = try await MSTokens.shared.token()
    r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    if let body { r.httpBody = body; r.setValue(type, forHTTPHeaderField: "Content-Type") }
    let (data, resp) = try await URLSession.shared.data(for: r)
    return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
  }

  static func fail(_ data: Data, _ code: Int) -> SiteError {
    let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let m = ((j?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(code)"
    if code == 401 { return SiteError("OneDrive: sign in with Microsoft again (Report tab › Office). " + m) }
    if code == 403 { return SiteError("OneDrive refused access: " + m + "\nA shared (SharePoint) folder may need the Files.ReadWrite.All permission on the Clarity Site app registration.") }
    return SiteError("OneDrive: " + m)
  }

  static func json(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
    let (d, c) = try await request(method, path, body: try body.map { try JSONSerialization.data(withJSONObject: $0) })
    guard (200..<300).contains(c) else { throw fail(d, c) }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
  }

  private static let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
  }()
  private static func date(_ s: Any?) -> Date? {
    guard let s = s as? String else { return nil }
    return iso.date(from: s) ?? ISO8601DateFormatter().date(from: s)
  }

  static func item(_ o: [String: Any], in parent: DriveRef) -> Item? {
    guard let id = o["id"] as? String, let name = o["name"] as? String else { return nil }
    if let remote = o["remoteItem"] as? [String: Any], let rid = remote["id"] as? String {
      let rd = (remote["parentReference"] as? [String: Any])?["driveId"] as? String
      return Item(id: id, name: name, isFolder: remote["folder"] != nil, modified: date(o["lastModifiedDateTime"]), ref: (rd, rid))
    }
    return Item(id: id, name: name, isFolder: o["folder"] != nil, modified: date(o["lastModifiedDateTime"]), ref: (parent.drive, id))
  }

  /// everything in a folder (all pages)
  static func children(_ dir: DriveRef) async throws -> [Item] {
    var out: [Item] = []
    var next: String? = dir.api + "/children?$top=500&$select=id,name,folder,file,remoteItem,lastModifiedDateTime"
    while let n = next {
      let j = try await json("GET", n)
      out += ((j["value"] as? [[String: Any]]) ?? []).compactMap { item($0, in: dir) }
      next = j["@odata.nextLink"] as? String
    }
    return out
  }

  static func sub(_ i: Item, of parent: DriveRef) -> DriveRef {
    DriveRef(drive: i.ref.drive, id: i.ref.id, name: i.name, path: parent.id == "root" && parent.drive == nil ? i.name : parent.path + " › " + i.name)
  }

  static func enc(_ name: String) -> String {
    name.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#&+;=:"))) ?? name
  }

  /// the folder called `name` in `dir` (any case), made if missing
  static func ensureFolder(_ name: String, in dir: DriveRef) async throws -> DriveRef {
    if let hit = try await children(dir).first(where: { $0.isFolder && $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return sub(hit, of: dir) }
    let (d, c) = try await request("POST", dir.api + "/children",
                                   body: try JSONSerialization.data(withJSONObject: ["name": name, "folder": [String: Any](), "@microsoft.graph.conflictBehavior": "fail"] as [String: Any]))
    if c == 409, let hit = try await children(dir).first(where: { $0.isFolder && $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return sub(hit, of: dir) }
    guard (200..<300).contains(c), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let i = item(o, in: dir) else { throw fail(d, c) }
    return sub(i, of: dir)
  }

  /// uploads a file; rename = make "name 1.pdf" when one is there, else leave the one that's there (returns nil)
  static func upload(_ src: URL, to dir: DriveRef, as name: String, rename: Bool) async throws -> String? {
    let mode = rename ? "rename" : "fail"
    let size = (try? FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int) ?? 0
    let target = dir.api + ":/" + enc(name) + ":"
    if size <= 4_000_000 {
      let (d, c) = try await request("PUT", target + "/content?@microsoft.graph.conflictBehavior=" + mode, body: try Data(contentsOf: src), type: "application/octet-stream")
      if c == 409 { return nil }
      guard (200..<300).contains(c) else { throw fail(d, c) }
      return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["name"] as? String ?? name
    }
    // big file (scan zip): upload session in 5 MB parts (multiple of 320 KiB)
    let (sd, sc) = try await request("POST", target + "/createUploadSession",
                                     body: try JSONSerialization.data(withJSONObject: ["item": ["@microsoft.graph.conflictBehavior": mode]]))
    if sc == 409 { return nil }
    guard (200..<300).contains(sc), let up = ((try? JSONSerialization.jsonObject(with: sd)) as? [String: Any])?["uploadUrl"] as? String,
          let upURL = URL(string: up) else { throw fail(sd, sc) }
    let fh = try FileHandle(forReadingFrom: src)
    defer { try? fh.close() }
    let part = 320 * 1024 * 16
    var offset = 0
    while offset < size {
      try fh.seek(toOffset: UInt64(offset))
      let chunk = try fh.read(upToCount: part) ?? Data()
      if chunk.isEmpty { break }
      // build 41: each part is retried (no signal for a moment); after a failed part the server is asked
      // where to carry on, so a big zip resumes instead of starting again
      var d = Data(), c = 0, tries = 0
      while true {
        var r = URLRequest(url: upURL)
        r.httpMethod = "PUT"
        r.timeoutInterval = 300
        r.setValue("bytes \(offset)-\(offset + chunk.count - 1)/\(size)", forHTTPHeaderField: "Content-Range")
        r.httpBody = chunk
        do {
          let (rd, resp) = try await URLSession.shared.data(for: r)
          d = rd; c = (resp as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
          d = Data(); c = -1
        }
        if (200..<300).contains(c) || c == 409 || tries >= 5 { break }
        tries += 1
        try await Task.sleep(nanoseconds: UInt64(tries) * 2_000_000_000)
        if let next = await nextExpected(upURL), next != offset { break }
      }
      if c == 409 { return nil }
      if !(200..<300).contains(c) {
        if let next = await nextExpected(upURL), next > offset, next < size { offset = next; continue }
        if c == -1 { throw SiteError("The scan zip upload stopped at \(offset / 1_048_576) of \(size / 1_048_576) MB (no signal). Send again to carry on.") }
        throw fail(d, c)
      }
      offset += chunk.count
      if c == 200 || c == 201 {
        return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["name"] as? String ?? name
      }
    }
    return name
  }

  /// where an upload session wants the next byte (nil when the session can't be read)
  private static func nextExpected(_ upURL: URL) async -> Int? {
    guard let (d, resp) = try? await URLSession.shared.data(from: upURL), (resp as? HTTPURLResponse)?.statusCode == 200,
          let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let r = (o["nextExpectedRanges"] as? [String])?.first, let n = Int(r.split(separator: "-").first ?? "") else { return nil }
    return n
  }
}

// MARK: - One set of folder operations: Files-app folder or OneDrive folder

enum OfficeDir: Hashable {
  case local(URL)
  case cloud(DriveRef)

  var name: String {
    switch self {
    case .local(let u): return u.lastPathComponent
    case .cloud(let r): return r.name
    }
  }
  var display: String {
    switch self {
    case .local(let u): return u.lastPathComponent
    case .cloud(let r): return "OneDrive › " + r.path
    }
  }
  var isCloud: Bool { if case .cloud = self { return true } else { return false } }

  /// Files-app folders need security-scoped access while they're used
  func beginAccess() -> Bool { if case .local(let u) = self { return u.startAccessingSecurityScopedResource() } else { return false } }
  func endAccess(_ started: Bool) { if started, case .local(let u) = self { u.stopAccessingSecurityScopedResource() } }
}

enum OfficeTarget {
  /// OneDrive (signed in + jobs folder picked) comes first, else the Files-app folder
  static func current() -> OfficeDir? {
    if MSAccount.signedIn, let r = OneDriveRoot.ref { return .cloud(r) }
    return OfficeFolder.resolve().map { .local($0) }
  }
  static var isSet: Bool { current() != nil }
  static var name: String { current()?.display ?? "not picked yet" }
}

enum OfficeIO {
  struct Entry { let name: String; let modified: Date?; let isFolder: Bool; let dir: OfficeDir? }

  static func list(_ d: OfficeDir) async throws -> [Entry] {
    switch d {
    case .local(let u):
      let urls = (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
      return urls.map { x in
        let v = try? x.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
        let folder = v?.isDirectory == true
        return Entry(name: x.lastPathComponent, modified: v?.contentModificationDate, isFolder: folder, dir: folder ? .local(x) : nil)
      }
    case .cloud(let r):
      return try await Graph.children(r).map { Entry(name: $0.name, modified: $0.modified, isFolder: $0.isFolder, dir: $0.isFolder ? .cloud(Graph.sub($0, of: r)) : nil) }
    }
  }

  /// lower-cased names of everything in the folder
  static func names(_ d: OfficeDir) async throws -> Set<String> {
    Set(try await list(d).map { $0.name.lowercased() })
  }

  static func ensure(_ name: String, in d: OfficeDir) async throws -> OfficeDir {
    switch d {
    case .local(let u):
      let x = u.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: x, withIntermediateDirectories: true)
      return .local(x)
    case .cloud(let r):
      return .cloud(try await Graph.ensureFolder(name, in: r))
    }
  }

  /// "a/b/c" made folder by folder
  static func ensurePath(_ path: String, in d: OfficeDir) async throws -> OfficeDir {
    var cur = d
    for p in path.split(separator: "/") { cur = try await ensure(String(p), in: cur) }
    return cur
  }

  /// copies a file in. rename: an existing file gets a "(2)" copy next to it; else the existing one is left and nil comes back
  static func put(_ src: URL, in d: OfficeDir, as name: String, rename: Bool) async throws -> String? {
    switch d {
    case .local(let u):
      let fm = FileManager.default
      var dest = u.appendingPathComponent(name)
      if fm.fileExists(atPath: dest.path) {
        guard rename else { return nil }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var n = 2
        repeat { dest = u.appendingPathComponent("\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")); n += 1 } while fm.fileExists(atPath: dest.path)
      }
      try fm.copyItem(at: src, to: dest)
      return dest.lastPathComponent
    case .cloud(let r):
      return try await Graph.upload(src, to: r, as: name, rename: rename)
    }
  }

  /// build 42: copies a file that is already in `from` into `to` without sending it again.
  /// OneDrive copies it on Microsoft's side (finishes a few seconds to minutes later); a local folder copies on the phone.
  static func copy(_ name: String, from: OfficeDir, to: OfficeDir) async throws -> String {
    switch (from, to) {
    case (.local(let a), .local):
      return try await put(a.appendingPathComponent(name), in: to, as: name, rename: true) ?? name
    case (.cloud(let a), .cloud(let b)):
      var parent: [String: Any] = ["id": b.id]
      if let d = b.drive { parent["driveId"] = d }
      let (d, c) = try await Graph.request("POST", a.api + ":/" + Graph.enc(name) + ":/copy?@microsoft.graph.conflictBehavior=rename",
                                           body: try JSONSerialization.data(withJSONObject: ["parentReference": parent, "name": name] as [String: Any]))
      guard c == 202 || (200..<300).contains(c) else { throw SiteError("OneDrive couldn't copy the zip (\(c)): " + String(decoding: d.prefix(200), as: UTF8.self)) }
      return name
    default:
      throw SiteError("The two folders aren't in the same place")
    }
  }
}

// MARK: - Pick the jobs folder on OneDrive

struct OneDriveFolderPicker: View {
  var onPick: (DriveRef) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      OneDriveFolderList(dir: .root, onPick: { r in onPick(r); dismiss() })
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
    }
  }
}

struct OneDriveFolderList: View {
  let dir: DriveRef
  var onPick: (DriveRef) -> Void
  @State private var items: [Graph.Item] = []
  @State private var loading = true
  @State private var error: String?

  var body: some View {
    List {
      Section {
        Button { onPick(dir) } label: {
          Label("Use \u{201C}\(dir.name)\u{201D} for the job folders", systemImage: "checkmark.circle.fill").font(.headline)
        }
      } footer: { Text("Open the folder that holds the job folders (J2701 – …), e.g. 1-CLARITY › 1 - JOBS 2027, then tap Use.") }
      if let error { Section { Text(error).font(.footnote).foregroundStyle(Fieldwork.red) } }
      Section {
        if loading { HStack { ProgressView(); Text("Reading OneDrive…").padding(.leading, 6) } }
        else if items.isEmpty && error == nil { Text("No folders in here.").foregroundStyle(Fieldwork.secondary) }
        ForEach(items, id: \.id) { i in
          NavigationLink {
            OneDriveFolderList(dir: Graph.sub(i, of: dir), onPick: onPick)
          } label: { Label(i.name, systemImage: "folder") }
        }
      } header: { Text(dir.path) }
    }
    .clarityScreen()
    .navigationTitle(dir.name)
    .navigationBarTitleDisplayMode(.inline)
    .task {
      do { items = try await Graph.children(dir).filter(\.isFolder).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
      catch { self.error = error.localizedDescription }
      loading = false
    }
  }
}

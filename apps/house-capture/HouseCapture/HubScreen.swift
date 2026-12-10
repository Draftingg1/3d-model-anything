import SwiftUI

// Build 45: the "Hub" tab – the Clarity Hub on the office PC, on the phone.
// The Hub writes  OneDrive/1-CLARITY/HUB/hub-phone.json  every few minutes.
// Buttons here write a small request to  1-CLARITY/HUB/requests/<id>.json ; the Hub on the PC picks it up
// (within about 30 s while it is open) and does it there. Emails are only ever drafts on the PC.
// Only the signed-in Microsoft account's own OneDrive is read, so nobody else sees your Hub.

// MARK: - data from the PC

struct HubData: Decodable {
  var at: String?
  var me: String?
  var strip: [HubStrip]?
  var jobs: [HubJob]?
  var emails: [HubMail]?
  var quotes: [HubQuote]?
  var suppliers: [HubSupplier]?
  var hours: HubHours?
  var counts: HubCounts?
}
struct HubCounts: Decodable { var due: Int?; var emails: Int?; var back: Int? }
struct HubStrip: Decodable, Identifiable {
  var c: String?; var k: String?; var t: String?; var s: String?
  var mail: String?; var job: String?; var title: String?; var quote: String?; var kind: String?
  var id: String { (k ?? "") + (t ?? "") + (s ?? "") }
}
struct HubJob: Decodable, Identifiable {
  var job: String?; var name: String?; var open: Int?; var over: Int?; var pct: Int?; var next: [String]?
  var id: String { (job ?? "") + (name ?? "") }
}
struct HubMail: Decodable, Identifiable {
  var id: String; var from: String?; var subject: String?; var score: Int?; var level: String?; var job: String?; var at: String?; var snippet: String?
}
struct HubQuote: Decodable, Identifiable {
  var id: String; var supplier: String?; var what: String?; var job: String?; var col: String?; var age: Int?; var usual: Bool?; var pdf: String?
}
struct HubSupplier: Decodable, Identifiable {
  var name: String; var avg: Double?; var usual: Bool?; var n: Int?
  var id: String { name }
}
struct HubHours: Decodable {
  var week: Int?; var today: Int?
  var rows: [HubHourRow]?
}
struct HubHourRow: Decodable, Identifiable { var job: String; var name: String?; var min: Int; var id: String { job } }

struct HubHit: Decodable, Identifiable {
  var type: String?; var title: String?; var sub: String?; var snip: String?; var prices: [String]?
  var id: String { (type ?? "") + (title ?? "") + (sub ?? "") }
}
struct HubAnswer: Decodable { var q: String?; var hits: [HubHit]? }

// MARK: - OneDrive

enum HubDrive {
  static let folder = "/me/drive/root:/1-CLARITY/HUB"

  static func load() async throws -> HubData? {
    let (d, c) = try await Graph.request("GET", folder + "/hub-phone.json:/content")
    if c == 404 { return nil }
    guard (200..<300).contains(c) else { throw Graph.fail(d, c) }
    return try JSONDecoder().decode(HubData.self, from: d)
  }

  /// asks the Hub on the PC to do something; returns the request id
  @discardableResult
  static func send(_ body: [String: Any]) async throws -> String {
    let id = UUID().uuidString
    var b = body
    b["id"] = id
    b["format"] = "Clarity Hub Phone v1"
    b["at"] = ISO8601DateFormatter().string(from: Date())
    let data = try JSONSerialization.data(withJSONObject: b)
    let (d, c) = try await Graph.request("PUT", folder + "/requests/" + id + ".json:/content", body: data, type: "application/json")
    guard (200..<300).contains(c) else { throw Graph.fail(d, c) }
    return id
  }

  static func answer(_ id: String) async -> HubAnswer? {
    guard let r = try? await Graph.request("GET", folder + "/answers/" + id + ".json:/content"), (200..<300).contains(r.1) else { return nil }
    return try? JSONDecoder().decode(HubAnswer.self, from: r.0)
  }
}

// MARK: - screen

struct HubScreen: View {
  enum Part: String, CaseIterable { case today = "Today", jobs = "Jobs", quotes = "Quotes", hours = "Hours" }
  @State private var part: Part = .today
  @State private var data: HubData?
  @State private var loading = false
  @State private var missing = false
  @State private var error: String?
  @State private var toast: String?
  @State private var done: Set<String> = []          // cards already acted on (hidden until the next update)
  @State private var qTab = "chase"
  @State private var askText = ""
  @State private var asking = false
  @State private var answer: HubAnswer?
  @State private var signedIn = MSAccount.signedIn
  @AppStorage(ClarityTheme.key) private var sunMode = false

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          header
          VStack(alignment: .leading, spacing: 10) {
            if !signedIn {
              signInCard
            } else if missing {
              infoCard("No Hub found", "Clarity Hub isn't running on your PC yet, or it hasn't saved anything to OneDrive › 1-CLARITY › HUB. Open the Hub on your office PC and pull down here to refresh.")
            } else if let error {
              infoCard("Couldn't load the Hub", error)
            } else if data == nil {
              ProgressView("Loading your Hub…").frame(maxWidth: .infinity).padding(.top, 40)
            } else {
              switch part {
              case .today: todayView
              case .jobs: jobsView
              case .quotes: quotesView
              case .hours: hoursView
              }
              if let at = data?.at {
                Text("Updated \(at.suffix(5)) from your PC · pull down to refresh")
                  .font(.caption).foregroundStyle(Fieldwork.secondary).frame(maxWidth: .infinity).padding(.top, 6)
              }
            }
          }
          .padding(.horizontal, 14).padding(.vertical, 12)
        }
      }
      .refreshable { await reload() }
      .background(Fieldwork.paper.ignoresSafeArea())
      .overlay(alignment: .bottom) {
        if let toast {
          Text(toast).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Fieldwork.navy, in: Capsule()).padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
      }
      .task { await reload() }
    }
    .preferredColorScheme(sunMode ? .light : .dark)
  }

  // MARK: header

  private var header: some View {
    let h = Calendar.current.component(.hour, from: Date())
    let greet = h < 12 ? "Morning" : h < 17 ? "Afternoon" : "Evening"
    return VStack(alignment: .leading, spacing: 10) {
      Text(Date().formatted(.dateTime.weekday(.wide).day().month(.wide)).uppercased())
        .font(.caption.weight(.semibold)).tracking(1.2).foregroundStyle(Fieldwork.headerText)
      Text(part == .today ? "\(greet), \(data?.me ?? "Brendan")" : part.rawValue)
        .font(.largeTitle.weight(.bold)).foregroundStyle(.white)
      HStack(spacing: 6) {
        ForEach(Part.allCases, id: \.self) { p in
          Button { withAnimation(.snappy) { part = p } } label: {
            Text(p.rawValue).font(.subheadline.weight(.bold)).frame(maxWidth: .infinity, minHeight: 36)
              .foregroundStyle(part == p ? Fieldwork.navy : Fieldwork.headerText)
              .background(part == p ? Color.white : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
          }.buttonStyle(.plain)
        }
      }
    }
    .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(LinearGradient(colors: [Color(red: 0.118, green: 0.227, blue: 0.373), Color(red: 0.086, green: 0.161, blue: 0.29)], startPoint: .top, endPoint: .bottom))
  }

  // MARK: today

  private var todayView: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        stat("\(data?.counts?.due ?? 0)", "due today", Fieldwork.red)
        stat("\(data?.counts?.emails ?? 0)", "emails", Fieldwork.amber)
        stat("\(data?.counts?.back ?? 0)", "prices back", Fieldwork.green)
      }
      askBox
      let items = (data?.strip ?? []).filter { !done.contains($0.id) }
      if items.isEmpty {
        infoCard("All clear", "Nothing overdue, urgent or waiting on you right now.")
      }
      ForEach(items) { s in stripCard(s) }
      let stripMail = Set(items.compactMap { $0.mail })
      let mails = (data?.emails ?? []).filter { !done.contains($0.id) && !stripMail.contains($0.id) }
      if !mails.isEmpty {
        ClaritySectionLabel(text: "Emails · most urgent first").padding(.top, 6)
        ForEach(mails.prefix(8)) { m in mailRow(m) }
      }
    }
  }

  private func stripCard(_ s: HubStrip) -> some View {
    let col = color(s.c)
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text((s.k ?? "").uppercased()).font(.caption2.weight(.heavy)).tracking(0.6).foregroundStyle(col)
        Spacer()
        if let j = s.job, !j.isEmpty { jobBadge(j) }
      }
      Text(s.t ?? "").font(.headline).foregroundStyle(Fieldwork.ink).lineLimit(3)
      if let sub = s.s, !sub.isEmpty { Text(sub).font(.footnote).foregroundStyle(Fieldwork.secondary) }
      HStack(spacing: 8) {
        if let m = s.mail {
          action("+ Task", primary: true) { await act(s.id, ["type": "task", "mail": m], "Task sent to the Job Manager") }
          action("Open on PC") { await act(nil, ["type": "open", "mail": m], "Opening on your PC") }
        } else if let q = s.quote, s.kind == "back" {
          action("Checked", primary: true) { await act(s.id, ["type": "checked", "quote": q], "Marked as checked") }
        } else if let q = s.quote, s.kind == "chase" {
          action("Chase", primary: true) { await act(s.id, ["type": "chase", "quote": q], "Chase draft made on your PC") }
          action("Got it") { await act(s.id, ["type": "got", "quote": q], "Marked as back") }
        } else if let title = s.title, s.kind == "task" {
          action("✓ Done", primary: true) { await act(s.id, ["type": "done", "job": s.job ?? "", "title": title], "Done – ticked off in the Job Manager") }
        }
      }.padding(.top, 4)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2).fill(col).frame(width: 4).padding(.vertical, 10) }
  }

  private func mailRow(_ m: HubMail) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text("\(m.score ?? 0)").font(.subheadline.weight(.heavy)).foregroundStyle(.black)
        .frame(width: 30, height: 30).background(levelColor(m.level), in: RoundedRectangle(cornerRadius: 8))
      VStack(alignment: .leading, spacing: 2) {
        Text("\(firstName(m.from)) – \(m.subject ?? "")").font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink).lineLimit(2)
        if let s = m.snippet, !s.isEmpty { Text(s).font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(2) }
      }
      Spacer(minLength: 4)
      Button { Task { await act(m.id, ["type": "task", "mail": m.id], "Task sent to the Job Manager") } } label: {
        Text("+ Task").font(.caption.weight(.bold)).padding(.horizontal, 9).padding(.vertical, 6)
          .foregroundStyle(.white).background(Fieldwork.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
      }.buttonStyle(.plain)
    }
    .padding(.vertical, 8)
    .overlay(alignment: .bottom) { Rectangle().fill(Fieldwork.rule).frame(height: 1) }
  }

  // MARK: jobs

  private var jobsView: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(data?.jobs ?? []) { j in
        DisclosureGroup {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(j.next ?? [], id: \.self) { t in
              HStack {
                Text(t).font(.subheadline).foregroundStyle(Fieldwork.ink)
                Spacer()
                Button { Task { await act("job" + t, ["type": "done", "job": j.job ?? "", "title": t], "Done – ticked off in the Job Manager") } } label: {
                  Image(systemName: done.contains("job" + t) ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(done.contains("job" + t) ? Fieldwork.green : Fieldwork.secondary)
                }.buttonStyle(.plain).accessibilityLabel("Mark \(t) done")
              }
            }
            if (j.next ?? []).isEmpty { Text("No open tasks").font(.subheadline).foregroundStyle(Fieldwork.secondary) }
          }.padding(.top, 6)
        } label: {
          HStack(spacing: 10) {
            Text("\((j.over ?? 0) > 0 ? (j.over ?? 0) : (j.open ?? 0))").font(.caption.weight(.heavy)).foregroundStyle(.black)
              .frame(minWidth: 24, minHeight: 22).background((j.over ?? 0) > 0 ? Fieldwork.red : Fieldwork.blue, in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
              Text([j.job, j.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")).font(.subheadline.weight(.bold)).foregroundStyle(Fieldwork.ink)
              Text((j.over ?? 0) > 0 ? "\(j.over ?? 0) overdue · \(j.open ?? 0) open" : "\(j.open ?? 0) open").font(.caption).foregroundStyle(Fieldwork.secondary)
            }
          }
        }
        .tint(Fieldwork.secondary)
        .padding(12).background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      }
    }
  }

  // MARK: quotes

  private var quotesView: some View {
    let qs = (data?.quotes ?? []).filter { !done.contains($0.id) }
    let tabs: [(String, String, Color)] = [("wait", "Waiting", Fieldwork.blue), ("chase", "Chase", Fieldwork.red), ("back", "Back", Fieldwork.green), ("done", "Done", Color.purple)]
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        ForEach(tabs, id: \.0) { t in
          let n = qs.filter { $0.col == t.0 }.count
          Button { qTab = t.0 } label: {
            Text("\(t.1) \(n)").font(.caption.weight(.bold)).frame(maxWidth: .infinity, minHeight: 34)
              .foregroundStyle(qTab == t.0 ? Color.black : Fieldwork.ink)
              .background(qTab == t.0 ? t.2 : Fieldwork.card, in: RoundedRectangle(cornerRadius: 9))
          }.buttonStyle(.plain)
        }
      }
      let list = qs.filter { $0.col == qTab }
      let tabColor: Color = tabs.first(where: { $0.0 == qTab })?.2 ?? Fieldwork.blue
      if list.isEmpty { Text("Nothing here.").foregroundStyle(Fieldwork.secondary).padding(.vertical, 8) }
      ForEach(list) { q in
        HStack(spacing: 10) {
          Text(qTab == "back" ? "IN" : "\(q.age ?? 0) d").font(.caption2.weight(.heavy)).foregroundStyle(.black)
            .padding(.horizontal, 6).padding(.vertical, 3).background(tabColor, in: RoundedRectangle(cornerRadius: 6))
          VStack(alignment: .leading, spacing: 1) {
            Text(q.supplier ?? "").font(.subheadline.weight(.bold)).foregroundStyle(Fieldwork.ink)
            Text([q.what, q.job].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(Fieldwork.secondary).lineLimit(2)
          }
          Spacer(minLength: 4)
          if q.col == "chase" || q.col == "wait" {
            smallButton("Chase") { await act(q.id, ["type": "chase", "quote": q.id], "Chase draft made on your PC") }
          } else if q.col == "back" {
            smallButton("Checked") { await act(q.id, ["type": "checked", "quote": q.id], "Marked as checked") }
          }
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(Fieldwork.rule).frame(height: 1) }
      }
      if !(data?.suppliers ?? []).isEmpty {
        ClaritySectionLabel(text: "Suppliers").padding(.top, 10)
        ForEach((data?.suppliers ?? []).prefix(10)) { s in
          HStack {
            Text(s.name).font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
            if s.usual == true { ClarityTag(text: "usual", color: Fieldwork.blue) }
            Spacer()
            Text(s.avg.map { String(format: "%.1f days", $0) } ?? "–").font(.caption).foregroundStyle(Fieldwork.secondary)
          }.padding(.vertical, 6)
        }
      }
      Text("Chase makes the email draft on your PC – you send it from Outlook.").font(.caption).foregroundStyle(Fieldwork.secondary).padding(.top, 6)
    }
  }

  // MARK: hours

  private var hoursView: some View {
    let rows = (data?.hours?.rows ?? []).filter { $0.job != "No job" }
    let maxMin = max(60, rows.map(\.min).max() ?? 60)
    let palette: [Color] = [.purple, Fieldwork.blue, Fieldwork.green, Fieldwork.amber, Fieldwork.red, .teal]
    return VStack(alignment: .leading, spacing: 10) {
      askBox
      HStack(spacing: 8) {
        stat(String(format: "%.1f", Double(data?.hours?.week ?? 0) / 60), "h this week", Fieldwork.ink)
        stat(String(format: "%.1f", Double(data?.hours?.today ?? 0) / 60), "h today", Fieldwork.ink)
        stat("\(rows.count)", "jobs", Fieldwork.ink)
      }
      if rows.isEmpty { Text("No hours counted yet this week. Keep the Hub open on your PC while you work.").font(.subheadline).foregroundStyle(Fieldwork.secondary) }
      ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
        VStack(alignment: .leading, spacing: 4) {
          Text([r.job, r.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")).font(.subheadline.weight(.bold)).foregroundStyle(Fieldwork.ink)
          GeometryReader { g in
            RoundedRectangle(cornerRadius: 5).fill(palette[i % palette.count])
              .frame(width: max(30, g.size.width * CGFloat(r.min) / CGFloat(maxMin)), height: 18)
              .overlay(alignment: .leading) {
                Text(String(format: "%.1f h", Double(r.min) / 60)).font(.caption2.weight(.heavy)).foregroundStyle(.black).padding(.leading, 6)
              }
          }.frame(height: 18)
        }.padding(.vertical, 4)
      }
    }
  }

  // MARK: ask

  private var askBox: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").foregroundStyle(Fieldwork.blue)
        TextField("Ask Clarity – e.g. what did we pay EPNS…", text: $askText)
          .textInputAutocapitalization(.never).submitLabel(.search)
          .onSubmit { Task { await ask() } }
          .foregroundStyle(Fieldwork.ink)
        if asking { ProgressView() }
      }
      .padding(.horizontal, 12).frame(minHeight: 46)
      .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Fieldwork.blue.opacity(0.7), lineWidth: 1))
      if let a = answer {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("\((a.hits ?? []).count) matches for “\(a.q ?? "")”").font(.caption.weight(.semibold)).foregroundStyle(Fieldwork.secondary)
            Spacer()
            Button("Close") { answer = nil }.font(.caption.weight(.bold))
          }
          ForEach((a.hits ?? []).prefix(8)) { h in
            VStack(alignment: .leading, spacing: 2) {
              Text((h.type ?? "").uppercased()).font(.caption2.weight(.heavy)).foregroundStyle(Fieldwork.blue)
              Text(h.title ?? "").font(.subheadline.weight(.semibold)).foregroundStyle(Fieldwork.ink)
              if let s = h.sub { Text(s).font(.caption).foregroundStyle(Fieldwork.secondary) }
              if let s = h.snip, !s.isEmpty { Text("…" + s + "…").font(.caption).foregroundStyle(Fieldwork.ink.opacity(0.85)).lineLimit(4) }
              if let p = h.prices, !p.isEmpty { Text(p.joined(separator: "  ·  ")).font(.caption.weight(.heavy)).foregroundStyle(Fieldwork.green) }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 12))
          }
        }
      }
    }
  }

  private func ask() async {
    let q = askText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty, !asking else { return }
    asking = true
    defer { asking = false }
    do {
      let id = try await HubDrive.send(["type": "ask", "q": q])
      show("Asked your PC – the answer comes in a moment")
      for _ in 0..<48 {                                     // up to 4 minutes
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        if let a = await HubDrive.answer(id) { answer = a; return }
      }
      show("No answer yet – is the Hub open on your PC?")
    } catch {
      show(error.localizedDescription)
    }
  }

  // MARK: pieces

  private var signInCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Sign in to see your Hub").font(.headline).foregroundStyle(Fieldwork.ink)
      Text("The Hub tab reads your own OneDrive (the Clarity Installations account), the same sign-in as Send to office.")
        .font(.subheadline).foregroundStyle(Fieldwork.secondary)
      Button {
        Task {
          do { try await MSAccount.signIn(); signedIn = MSAccount.signedIn; await reload() } catch { self.error = error.localizedDescription }
        }
      } label: {
        Text("Sign in with Microsoft").font(.body.weight(.bold)).frame(maxWidth: .infinity, minHeight: 48)
          .foregroundStyle(.white).background(Fieldwork.navy, in: RoundedRectangle(cornerRadius: 12))
      }.buttonStyle(.plain)
    }
    .padding(16).background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 16))
  }

  private func infoCard(_ t: String, _ s: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(t).font(.headline).foregroundStyle(Fieldwork.ink)
      Text(s).font(.subheadline).foregroundStyle(Fieldwork.secondary)
    }
    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
    .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 16))
  }

  private func stat(_ v: String, _ l: String, _ c: Color) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(v).font(.title2.weight(.bold)).foregroundStyle(c)
      Text(l).font(.caption).foregroundStyle(Fieldwork.secondary)
    }
    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
    .background(Fieldwork.card, in: RoundedRectangle(cornerRadius: 12))
  }

  private func jobBadge(_ j: String) -> some View {
    Text(j.uppercased()).font(.caption2.weight(.heavy)).foregroundStyle(.black).lineLimit(1)
      .padding(.horizontal, 6).padding(.vertical, 2)
      .background(Color(red: 0.49, green: 0.83, blue: 0.99), in: RoundedRectangle(cornerRadius: 5))
  }

  private func action(_ t: String, primary: Bool = false, _ run: @escaping () async -> Void) -> some View {
    Button { Task { await run() } } label: {
      Text(t).font(.footnote.weight(.bold)).padding(.horizontal, 12).frame(minHeight: 34)
        .foregroundStyle(primary ? Color.white : Fieldwork.ink)
        .background(primary ? Fieldwork.navy : Fieldwork.rule, in: RoundedRectangle(cornerRadius: 9))
    }.buttonStyle(.plain)
  }

  private func smallButton(_ t: String, _ run: @escaping () async -> Void) -> some View {
    Button { Task { await run() } } label: {
      Text(t).font(.caption.weight(.bold)).padding(.horizontal, 10).frame(minHeight: 30)
        .foregroundStyle(.white).background(Fieldwork.navy, in: RoundedRectangle(cornerRadius: 8))
    }.buttonStyle(.plain)
  }

  private func color(_ c: String?) -> Color {
    switch c {
    case "bad": return Fieldwork.red
    case "warn": return Fieldwork.amber
    case "good": return Fieldwork.green
    default: return Fieldwork.blue
    }
  }
  private func levelColor(_ l: String?) -> Color { l == "URGENT" ? Fieldwork.red : l == "SOON" ? Fieldwork.amber : Fieldwork.green }
  private func firstName(_ s: String?) -> String { (s ?? "").split(separator: " ").first.map(String.init) ?? "" }

  private func act(_ hideID: String?, _ body: [String: Any], _ ok: String) async {
    do {
      try await HubDrive.send(body)
      if let hideID { withAnimation { _ = done.insert(hideID) } }
      show(ok)
    } catch {
      show(error.localizedDescription)
    }
  }

  private func show(_ t: String) {
    withAnimation { toast = t }
    Task { try? await Task.sleep(nanoseconds: 2_600_000_000); withAnimation { if toast == t { toast = nil } } }
  }

  private func reload() async {
    signedIn = MSAccount.signedIn
    guard signedIn, !loading else { return }
    loading = true
    defer { loading = false }
    do {
      if let d = try await HubDrive.load() { data = d; missing = false; error = nil; done = [] } else { missing = true }
    } catch {
      self.error = error.localizedDescription
    }
  }
}

/// Sites (everything as before) + the new Hub tab
struct RootTabs: View {
  @AppStorage(ClarityTheme.key) private var sunMode = false
  var body: some View {
    TabView {
      HomeView()
        .tabItem { Label("Sites", systemImage: "building.2") }
      HubScreen()
        .tabItem { Label("Hub", systemImage: "square.grid.2x2.fill") }
    }
    .tint(Fieldwork.blue)
    .preferredColorScheme(sunMode ? .light : .dark)
  }
}

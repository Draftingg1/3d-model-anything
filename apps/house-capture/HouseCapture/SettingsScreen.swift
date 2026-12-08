import SwiftUI
import UniformTypeIdentifiers

/// One place for the Microsoft account, the OneDrive jobs folder and the app's own state
struct SettingsScreen: View {
  @State private var msSignedIn = MSAccount.signedIn
  @State private var msUser = MSAccount.user
  @State private var cloud = OneDriveRoot.ref
  @State private var filesName = OfficeFolder.isSet ? OfficeFolder.name : "not picked"
  @State private var pickingCloud = false
  @State private var pickingFiles = false
  @State private var working = false
  @State private var error: String?

  var body: some View {
    List {
      Section {
        if msSignedIn {
          Label(msUser ?? "Signed in", systemImage: "person.crop.circle.badge.checkmark")
          Button("Sign out", role: .destructive) {
            MSAccount.signOut(); msSignedIn = false; msUser = nil; cloud = nil
          }
        } else {
          Button { signIn() } label: {
            Label(working ? "Signing in…" : "Sign in with Microsoft", systemImage: "person.badge.key.fill").font(.headline)
          }.disabled(working)
        }
      } header: { Text("Microsoft account") } footer: {
        Text("Sign in once with your Clarity email. The app stays signed in on this device; Send to office then uploads straight to the company OneDrive.")
      }

      Section {
        HStack {
          Label(cloud?.path ?? "Not picked yet", systemImage: "cloud.fill").lineLimit(2)
          Spacer()
          Button(cloud == nil ? "Pick" : "Change") { pickingCloud = true }.disabled(!msSignedIn)
        }
      } header: { Text("OneDrive jobs folder") } footer: {
        Text("The folder that holds the job folders (J2701 – …), e.g. 1-CLARITY › 1 - JOBS 2027.")
      }

      Section {
        HStack {
          Label(filesName, systemImage: "folder").lineLimit(1)
          Spacer()
          Button(OfficeFolder.isSet ? "Change" : "Pick") { pickingFiles = true }
        }
      } header: { Text("Files-app folder") } footer: {
        Text("Only used when you're not signed in with Microsoft.")
      }

      Section {
        Label(PromptDepth.available ? "AI depth model installed (Sharpen model)" : "AI depth model not in this build",
              systemImage: PromptDepth.available ? "checkmark.seal.fill" : "exclamationmark.triangle")
        Label(CaptureController.isSupported ? "LiDAR scanner: yes" : "LiDAR scanner: no (scanning areas is off)", systemImage: "sensor.tag.radiowaves.forward")
        Label("Build 37", systemImage: "number")
      } header: { Text("This device") }
    }
    .clarityScreen()
    .navigationTitle("Settings")
    .navigationBarTitleDisplayMode(.inline)
    .sheet(isPresented: $pickingCloud) {
      OneDriveFolderPicker { r in OneDriveRoot.ref = r; cloud = r }
    }
    .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.folder]) { r in
      switch r {
      case .success(let url):
        do { try OfficeFolder.remember(url); filesName = OfficeFolder.name } catch { self.error = "That folder can't be remembered: " + error.localizedDescription }
      case .failure(let e): error = e.localizedDescription
      }
    }
    .alert("Something went wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
      Button("OK") { error = nil }
    } message: { Text(error ?? "") }
  }

  private func signIn() {
    working = true
    Task {
      do {
        try await MSAccount.signIn()
        msSignedIn = MSAccount.signedIn
        msUser = MSAccount.user
        if OneDriveRoot.ref == nil { pickingCloud = true }
      } catch { self.error = error.localizedDescription }
      working = false
    }
  }
}

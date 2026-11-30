import AppKit
import SereinCore
import SwiftUI

/// Settings › Privacy in three sections: what Serein sees (the page you're viewing, cookie and
/// consent banners, sites it treats differently, sites where routine steps go ahead, sites it
/// stays signed in to, tools that sites offer),
/// what it keeps (history, task recordings, chats from Claude Code and Codex, Clear saved data…),
/// and web pages (site permissions, ads and trackers). The two switches that say what Serein sees
/// keep their whole notes in view. The keys are the old groups' keys.
struct PrivacySettings: View {
  @ObservedObject var browser: BrowserModel
  /// Clear saved data…: ReferenceSettings shows its sheet (the counts come before anything goes).
  @Binding var confirmClear: Bool
  @Environment(\.palette) private var p
  /// One page: what Serein sees, what it keeps, then web pages; every former sub-page is a section
  /// under its part (`SettingsInline`).
  var body: some View {
    VStack(alignment: .leading, spacing: 32) {
      // 1. Serein
      PrivacyPage(browser: browser, confirmClear: $confirmClear, part: .sees)
      ForEach([PrivacyKey.allowed, PrivacyKey.mac], id: \.self, content: section)
      // 2. History & data
      SettingsSection(PrivacyKey.history, title: "History & data") {
        PrivacyHistorySettings(browser: browser, confirmClear: $confirmClear)
      }
      // 3. Sites Serein treats differently
      SettingsSection(PrivacyKey.sites, title: PrivacyKey.titles[PrivacyKey.sites] ?? "Sites Serein treats differently") {
        SiteRuleSettings()
      }
      // Advanced · 6
      SettingsAdvanced(page: "Privacy", count: 6) {
        PrivacyPage(browser: browser, confirmClear: $confirmClear, part: .banners)
        PrivacyHistoryAdvanced(browser: browser)
        ForEach(
          [PrivacyKey.signIns, PrivacyKey.permissions, PrivacyKey.blocking, PrivacyKey.chats, PrivacyKey.pageTools],
          id: \.self, content: section)
      }
    }
  }
  private func section(_ key: String) -> some View {
    SettingsSection(key, title: PrivacyKey.titles[key] ?? key) { sub(key) }
  }
  @ViewBuilder private func sub(_ key: String) -> some View {
    switch key {
    case PrivacyKey.mac: MacPermissionsSettings()
    case PrivacyKey.allowed:
      if let controller = RelayController.shared {
        RelayAsksSettings(relay: controller.relay, controller: controller)
      } else {
        SereinUnavailable().frame(height: 80)
      }
    case PrivacyKey.signIns:
      SettingsBlock("Sites Serein stays signed in to") { KeptSignInSettings(browser: browser) }
    case PrivacyKey.pageTools:
      SettingsBlock("Page tools") { PageToolSettings() }
    case PrivacyKey.chats:
      SettingsBlock("Chats on this Mac") { SessionDiscoverySettings() }
    case PrivacyKey.permissions:
      SettingsBlock("Permissions") {
        SitePermissionSettings(browser: browser)
        Divider().overlay(p.line)
        SiteListSettings()
      }
    case PrivacyKey.blocking:
      SettingsBlock("Ads and trackers") { BlockingSettings() }
    default: EmptyView()
    }
  }
  static func title(_ key: String) -> String { PrivacyKey.titles[key] ?? "Privacy" }
}

/// The sub-pages of Privacy.
enum PrivacyKey {
  static let history = "history"
  static let sites = "sites"
  static let routineSites = "routine-sites"
  static let signIns = "sign-ins"
  static let pageTools = "page-tools"
  static let chats = "chats"
  static let permissions = "permissions"
  static let blocking = "blocking"
  static let mac = "mac"
  static let allowed = "allowed"
  static let titles: [String: String] = [
    mac: "Mac permissions", allowed: "Allowed without asking",
    history: "History", sites: "Sites Serein treats differently", routineSites: "Routine steps go ahead on",
    signIns: "Sites Serein stays signed in to",
    pageTools: "Tools that sites offer", chats: "Chats on this Mac", permissions: "Site permissions", blocking: "Ads and trackers",
  ]
}

private struct PrivacyPage: View {
  enum Part { case sees, banners }
  @ObservedObject var browser: BrowserModel
  @Binding var confirmClear: Bool
  let part: Part
  /// Privacy › Let Serein see the page you are viewing (the page chip).
  @GateStorage(SereinPageChip.shareKey, unreadable: false) private var sharePage = true
  /// Privacy › Most private choice by default (cookie and consent overlays on task pages).
  @GateStorage(BrowserModel.mostPrivateKey) private var mostPrivate = true
  var body: some View {
    switch part {
    case .sees: SettingsRowList("Serein") { sees }
    case .banners: SettingsRowList("On task pages") { banners }
    }
  }
  @ViewBuilder private var sees: some View {
    SettingsSwitchRow(
      title: "The page you're viewing",
      answer: "Title and site only; reads on request.",
      isOn: Binding(get: { sharePage }, set: { on in
        sharePage = on
        SereinPageChip.shared.refresh()
      }),
      label: "Let Serein see the page you are viewing"
    ) {
      SettingsGlyphTile(systemName: "macwindow")
    }
  }
  /// Under Advanced: the choice Serein makes on a cookie or consent banner.
  @ViewBuilder private var banners: some View {
    SettingsSwitchRow(
      title: "Cookie and consent banners",
      answer: "Picks least-sharing option; never auto-accepts.",
      isOn: $mostPrivate, label: "Most private choice by default",
      info: "When a cookie, consent or survey banner covers a page a task works on, Serein picks the option that shares the least, such as Reject all, and the task shows what it chose. It never accepts all cookies without asking you."
    ) {
      SettingsGlyphTile(systemName: "hand.raised")
    }
  }
}

/// Privacy › History & data: save history, keep history duration, task recordings, and clear saved data.
private struct PrivacyHistorySettings: View {
  @ObservedObject var browser: BrowserModel
  @Binding var confirmClear: Bool
  @AppStorage("serein.retentionDays") private var retentionDays = 0
  @AppStorage(TaskRecordings.keepKey) private var taskRecordingDays = 0
  private static let recordingChoices: [SettingsChoice<Int>] = [
    SettingsChoice(value: 0, label: "Until quit"), SettingsChoice(value: 1, label: "1 day"), SettingsChoice(value: 7, label: "7 days"),
  ]
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      SettingsBlock("History & data") {
        Toggle("Save history", isOn: $browser.historyEnabled)
          .toggleStyle(SettingsToggleStyle())
        SettingsPopUp("Keep history", selection: $retentionDays, choices: [
          SettingsChoice(value: 0, label: "Forever"), SettingsChoice(value: 30, label: "30 days"),
          SettingsChoice(value: 90, label: "90 days"), SettingsChoice(value: 365, label: "1 year"),
        ])
      }
      SettingsRowList {
        SettingsChoiceRow(
          title: "Task recordings", answer: "Kept on this Mac only.",
          selection: $taskRecordingDays, choices: Self.recordingChoices,
          info: "Record this task is in a task’s Options. Recordings stay on this Mac and are never shown to the AI. Unsaved ones are deleted after this time, or when Serein quits for Until quit; Save… keeps a copy where you choose. The pictures of Serein's computer in a task's steps are kept for the same time."
        ) {
          SettingsGlyphTile(systemName: "record.circle")
        }
        SettingsSummaryRow(
          title: "Clear saved data…", answer: "History, cookies, chats, and more.",
          danger: true, hint: "Opens the choice of what to clear", open: { confirmClear = true }
        ) {
          SettingsGlyphTile(systemName: "trash")
        }
      }
    }
  }
}

/// Advanced history and local library controls folded under Privacy › Advanced.
private struct PrivacyHistoryAdvanced: View {
  @ObservedObject var browser: BrowserModel
  @GateStorage(FeaturePolicy.key(.timeline), unreadable: false) private var autoTimeline = false
  @GateStorage(BrowserTab.excludedSitesKey) private var excludedSites = ""
  var body: some View {
    SettingsBlock("Local library") {
      Toggle("Organize history automatically", isOn: $autoTimeline)
        .toggleStyle(SettingsToggleStyle())
      SettingsNote("Sends saved excerpts to your AI app.")
      KeptSettingsRow()
      HStack {
        Text("Storage")
        Spacer()
        Button("Show in Finder") { NSWorkspace.shared.open(browser.library.root) }
      }
      Button("Delete older history now") { browser.applyRetention() }
      TextField("Do not save these sites (comma separated)", text: $excludedSites)
        .textFieldStyle(.serein)
    }
  }
}

import SereinCore
import SwiftUI

/// A settings card: a small uppercase caption above an opaque card. Controls inside sit 16 points
/// apart; a `SettingsNote` tucks in 4 points under the control it explains.
struct SettingsGroup<Content: View>: View {
  var title: String
  var info: String?
  @ViewBuilder var content: () -> Content
  init(_ title: String, info: String? = nil, @ViewBuilder content: @escaping () -> Content) {
    self.title = title
    self.info = info
    self.content = content
  }
  @Environment(\.palette) var p
  @Environment(\.settingsSectionTitle) private var section
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !repeatsSection(title, section) || info != nil {
        // A caption in 12 `secondary`, as every other Settings caption (no capitals, no weight).
        HStack(spacing: 4) {
          if !repeatsSection(title, section) {
            Text(verbatim: title).font(AssistantType.meta).foregroundStyle(p.secondary)
              .padding(.leading, 2).accessibilityAddTraits(.isHeader)
          }
          if let info { InfoPopoverButton(text: info, label: "About \(title.lowercased())") }
        }
      }
      VStack(alignment: .leading, spacing: 16, content: content).font(UIStyle.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).settingsCard()
    }.id(title)
  }
}

/// Help text under a control: meta size, secondary color, 4 points below the control.
struct SettingsNote: View {
  var text: String
  init(_ text: String) { self.text = text }
  var body: some View {
    Text(text).role(.meta).fixedSize(horizontal: false, vertical: true).padding(.top, -12)
  }
}

/// Settings booleans: label on the leading edge, a mini switch on the trailing edge.
struct SettingsToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(alignment: .center, spacing: 12) {
      configuration.label.frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
      // The switch keeps the label for VoiceOver; only its visual copy is hidden.
      Toggle(isOn: configuration.$isOn) { configuration.label }
        .toggleStyle(SereinSwitchStyle(labeled: false))
    }.contentShape(Rectangle())
  }
}

/// The on-off switch, on `solid` while on: white in dark, near-black in light. AppKit's own switch
/// draws a white tint as gray, which reads as off. VoiceOver is given the native switch.
struct SereinSwitchStyle: ToggleStyle {
  /// False draws the switch alone: `labelsHidden()` does not reach a custom style. VoiceOver reads
  /// the label either way.
  var labeled = true
  func makeBody(configuration: Configuration) -> some View { SereinSwitch(configuration: configuration, labeled: labeled) }
}

private struct SereinSwitch: View {
  let configuration: ToggleStyleConfiguration
  let labeled: Bool
  /// Grok's `.toggle`: 32 by 20, a 16 white knob, the primary plate when on.
  private static let width: CGFloat = 32
  private static let height: CGFloat = 20
  private static let inset: CGFloat = 2
  @Environment(\.palette) private var p
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// A locked row dims as a whole (`settingsLocked`), so the switch does not dim again inside it.
  @Environment(\.settingsRowLocked) private var locked
  private var on: Bool { configuration.isOn }
  var body: some View {
    let knob = Self.height - Self.inset * 2
    HStack(spacing: 8) {
      if labeled { configuration.label }
      Button { configuration.isOn.toggle() } label: {
        Capsule().fill(on ? p.solid : p.track)
          .overlay(Capsule().strokeBorder(on ? Color.clear : p.line, lineWidth: UIStyle.hairline))
          .frame(width: Self.width, height: Self.height)
          .overlay(alignment: .leading) {
            Circle().fill(on ? p.onSolid : Color.white).frame(width: knob, height: knob)
              .shadow(color: Color(hex: 0x1C1C1C).opacity(0.12), radius: 1.5, y: 1)
              .offset(x: on ? Self.width - knob - Self.inset : Self.inset)
          }
          .keyboardFocusRing(Capsule())
          .opacity(enabled || locked ? 1 : 0.4)
          .contentShape(Capsule())
      }.buttonStyle(.pressable)
        .animation(reduceMotion ? nil : .timingCurve(0.2, 0, 0, 1, duration: 0.2), value: on)
        .accessibilityRepresentation {
          Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
  }
}

/// A small info glyph that shows a longer explanation in a popover.
struct InfoPopoverButton: View {
  var text: String
  var label = "More information"
  @State private var open = false
  @Environment(\.palette) var p
  var body: some View {
    Button { open.toggle() } label: {
      InterfaceIcon(systemName: "info.circle", size: 13).foregroundStyle(p.secondary)
        .frame(width: 20, height: 20).contentShape(Rectangle())
    }.buttonStyle(.pressable).help(label).accessibilityLabel(label)
      .popover(isPresented: $open, arrowEdge: .bottom) {
        Text(text).font(UIStyle.meta).foregroundStyle(p.secondary)
          .fixedSize(horizontal: false, vertical: true).frame(width: 300, alignment: .leading)
          .padding(14)
      }
  }
}

private struct SettingsRowLockedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
  var settingsRowLocked: Bool {
    get { self[SettingsRowLockedKey.self] }
    set { self[SettingsRowLockedKey.self] = newValue }
  }
}

extension View {
  /// A row that cannot change now: the row at 40% and disabled, with why in a few words under it
  /// at full strength ("Serein's computer is off"). VoiceOver hears the reason as the hint. Nil
  /// leaves the row as it is.
  func settingsLocked(_ reason: String?) -> some View { modifier(SettingsLock(reason: reason)) }
}
private struct SettingsLock: ViewModifier {
  let reason: String?
  func body(content: Content) -> some View {
    if let reason {
      VStack(alignment: .leading, spacing: 4) {
        content.disabled(true).opacity(0.4).environment(\.settingsRowLocked, true)
        Text(verbatim: reason).role(.meta).fixedSize(horizontal: false, vertical: true)
      }.accessibilityElement(children: .combine).accessibilityHint(reason)
    } else {
      content
    }
  }
}

/// Revert and Save for a page that saves at all, shown only while something is unsaved: a page
/// with nothing changed has no dead buttons. A refusal from the last Save shows in `danger` at its
/// leading edge. `subject` finishes VoiceOver's labels ("Save the job and the instructions").
struct SettingsSaveBar: View {
  let changed: Bool
  var problem: String?
  var subject = "the changes"
  let revert: () -> Void
  let save: () -> Void
  @Environment(\.palette) private var p
  var body: some View {
    if changed {
      HStack(spacing: 8) {
        if let problem { Text(verbatim: problem).font(AssistantType.meta).foregroundStyle(p.danger).lineLimit(2) }
        Spacer(minLength: 0)
        Button("Revert", action: revert).buttonStyle(QuietButton())
          .accessibilityLabel("Revert \(subject) to the saved ones")
        Button("Save", action: save).buttonStyle(PrimaryButton())
          .keyboardShortcut(.return, modifiers: .command)
          .accessibilityLabel("Save \(subject)")
      }
    }
  }
}

/// A settings place that is loading (`LoadingStage`): nothing for the first 0.2 seconds, so a
/// fast load never flashes, then skeleton lines (`SkeletonBar`), then from 8 seconds one plain
/// line that it is slow, with Try again when the place can start over. Each stage swaps in at
/// once; the blank stage keeps the skeleton's room, so nothing below it moves at 0.2 seconds.
struct SettingsLoading: View {
  var lines = 2
  var retry: (() -> Void)?
  @State private var stage = LoadingStage.blank
  @State private var attempt = 0
  var body: some View {
    Group {
      if stage == .slow {
        HStack(spacing: 8) {
          Text("Taking longer than usual.").role(.meta)
          if let retry {
            Button("Try again") {
              stage = .blank
              attempt += 1
              retry()
            }.buttonStyle(QuietButton())
          }
        }
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(0..<max(1, lines), id: \.self) { line in
            SkeletonBar(width: line == lines - 1 && lines > 1 ? 160 : nil, height: 12)
          }
        }.opacity(stage == .skeleton ? 1 : 0)
          .accessibilityElement().accessibilityLabel("Loading")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: attempt) {
      let start: ContinuousClock.Instant = .now
      for moment in LoadingStage.moments {
        do { try await Task.sleep(until: start + .seconds(moment), clock: .continuous) } catch { return }
        stage = LoadingStage(waited: moment)
      }
    }
  }
}

/// Generic pill/segmented selector styled with Serein's palette.
struct SereinSegmentedPicker<SelectionValue: Hashable>: View {
  var title: String? = nil
  @Binding var selection: SelectionValue
  var options: [(value: SelectionValue, label: String)]
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reduceMotion

  init(_ title: String? = nil, selection: Binding<SelectionValue>, options: [(value: SelectionValue, label: String)]) {
    self.title = title
    self._selection = selection
    self.options = options
  }

  init(_ title: String? = nil, selection: Binding<SelectionValue>, choices: [SettingsChoice<SelectionValue>]) {
    self.title = title
    self._selection = selection
    self.options = choices.map { ($0.value, $0.label) }
  }

  var body: some View {
    let outer = RoundedRectangle(cornerRadius: 8, style: .continuous)
    let inner = RoundedRectangle(cornerRadius: UIStyle.controlRadius, style: .continuous)
    HStack(spacing: 2) {
      ForEach(Array(options.enumerated()), id: \.offset) { _, option in
        let selected = selection == option.value
        Button {
          selection = option.value
        } label: {
          Text(option.label)
            .font(UIStyle.font(13, weight: selected ? .medium : .regular))
            .foregroundStyle(selected ? p.ink : p.secondary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(selected ? p.card : .clear, in: inner)
            .overlay(inner.strokeBorder(selected ? p.line : .clear, lineWidth: UIStyle.hairline))
            .shadow(color: selected ? p.shadow(0.14) : .clear, radius: 2, y: 1)
            .contentShape(inner)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(option.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .padding(2)
    .background(p.track, in: outer)
    .overlay(outer.strokeBorder(p.line, lineWidth: UIStyle.hairline))
    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selection)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(title ?? "Selection")
  }
}

/// Selectable card control styled with Serein's `p.card`, `p.selected`, and `p.accent`.
struct SereinChoiceCard<Content: View>: View {
  var selected: Bool
  var action: () -> Void
  @ViewBuilder var content: () -> Content
  @State private var hovered = false
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reduceMotion

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: UIStyle.panelRadius, style: .continuous)
    Button(action: action) {
      content()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(selected ? p.selected : hovered ? p.hover : p.card, in: shape)
        .overlay(shape.strokeBorder(selected ? p.accent : p.line, lineWidth: selected ? 1.5 : UIStyle.hairline))
        .contentShape(shape)
    }
    .buttonStyle(.pressable)
    .keyboardFocusRing(shape)
    .onHover { hovered = $0 }
    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// Selectable radio group styled with Serein's `p.card`, `p.selected`, and `p.accent`.
struct SereinRadioGroup<SelectionValue: Hashable>: View {
  var title: String? = nil
  @Binding var selection: SelectionValue
  var options: [(value: SelectionValue, label: String, detail: String?)]
  var axis: Axis = .vertical
  @Environment(\.palette) private var p

  init(
    _ title: String? = nil,
    selection: Binding<SelectionValue>,
    axis: Axis = .vertical,
    options: [(value: SelectionValue, label: String, detail: String?)]
  ) {
    self.title = title
    self._selection = selection
    self.axis = axis
    self.options = options
  }

  init(
    _ title: String? = nil,
    selection: Binding<SelectionValue>,
    axis: Axis = .vertical,
    options: [(value: SelectionValue, label: String)]
  ) {
    self.title = title
    self._selection = selection
    self.axis = axis
    self.options = options.map { ($0.value, $0.label, nil) }
  }

  var body: some View {
    Group {
      if axis == .horizontal {
        HStack(alignment: .top, spacing: 12) { rows }
      } else {
        VStack(alignment: .leading, spacing: 8) { rows }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(title ?? "Options")
  }

  @ViewBuilder private var rows: some View {
    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
      let selected = selection == option.value
      Button {
        selection = option.value
      } label: {
        HStack(alignment: .top, spacing: 8) {
          ZStack {
            Circle()
              .strokeBorder(selected ? p.accent : p.line, lineWidth: selected ? 4.5 : 1.5)
              .frame(width: 15, height: 15)
            if selected {
              Circle().fill(p.onSolid).frame(width: 5, height: 5)
            }
          }.padding(.top, 2)
          VStack(alignment: .leading, spacing: 2) {
            Text(option.label).font(UIStyle.body).foregroundStyle(p.ink)
            if let detail = option.detail {
              Text(detail).role(.meta).fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(selected ? p.selected.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: UIStyle.controlRadius))
        .contentShape(Rectangle())
      }
      .buttonStyle(.pressable)
      .hoverWash(in: RoundedRectangle(cornerRadius: UIStyle.controlRadius))
      .accessibilityLabel(option.detail.map { "\(option.label), \($0)" } ?? option.label)
      .accessibilityAddTraits(selected ? .isSelected : [])
    }
  }
}

/// Shared sheet frame with a fixed header, scrolling body, fixed footer, and Serein's menu host
/// and control styles baked in.
struct SereinSheet<Content: View, Footer: View>: View {
  var title: String
  var subtitle: String? = nil
  var back: (() -> Void)? = nil
  var backTitle = "‹ New team"
  @ViewBuilder var footer: () -> Footer
  @ViewBuilder var content: () -> Content
  @Environment(\.palette) var p
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 4) {
        if let back {
          Button(action: back) { Text(backTitle).font(UIStyle.meta).foregroundStyle(p.secondary) }
            .buttonStyle(.pressable).keyboardShortcut("[", modifiers: .command)
            .accessibilityLabel("Back")
        }
        Text(title).role(.title).lineLimit(1).accessibilityAddTraits(.isHeader)
        if let subtitle { Text(subtitle).role(.meta) }
      }.padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 16)
      ScrollView {
        VStack(alignment: .leading, spacing: 16, content: content).padding(.horizontal, 24).padding(.bottom, 16)
          .frame(maxWidth: .infinity, alignment: .leading)
      }.scrollBounceBehavior(.basedOnSize)
      Rectangle().fill(p.line).frame(height: 1)
      HStack(spacing: 8) { footer() }.padding(.horizontal, 24).frame(height: 52)
    }
    .sereinMenuHost()
    .environment(\.palette, p)
    .buttonStyle(QuietButton())
    .toggleStyle(SettingsToggleStyle())
  }
}

typealias SheetFrame = SereinSheet

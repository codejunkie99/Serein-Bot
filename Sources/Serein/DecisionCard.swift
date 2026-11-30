import SereinCore
import SwiftUI

/// One selectable option in `DecisionCardView`.
struct DecisionCardOption: Identifiable {
  let id: String
  let title: String
  let detail: String?
  let isRecommended: Bool
  let pick: () -> Void
}

/// One pending decision surfaced above the composer (either a multi-option `QuestionForm` or a
/// dockable `Approval` gate).
struct DecisionCardItem: Identifiable {
  let id: String
  let sourceTitle: String
  let question: String
  let options: [DecisionCardOption]
  let askedAt: Date
  let submitFreeText: ((String) -> Void)?

  @MainActor
  static func items(from relay: RelayOrchestrator) -> [DecisionCardItem] {
    let formItems: [DecisionCardItem] = relay.questionForms.compactMap { form in
      guard let first = form.questions.first else { return nil }
      let rawChoices = Array(first.choices.prefix(5))
      let options: [DecisionCardOption] = rawChoices.enumerated().map { idx, choice in
        let parsed = parseChoice(choice, index: idx)
        return DecisionCardOption(
          id: "\(form.id)-\(idx)-\(choice)",
          title: parsed.title,
          detail: parsed.detail,
          isRecommended: parsed.recommended
        ) {
          relay.answer(form, [first.id: choice])
          AffectAnnouncement.post("Answered \(form.title)")
        }
      }
      return DecisionCardItem(
        id: "form:\(form.id)",
        sourceTitle: form.title,
        question: first.label,
        options: options,
        askedAt: form.askedAt
      ) { text in
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        relay.answer(form, [first.id: trimmed])
        AffectAnnouncement.post("Answered \(form.title)")
      }
    }

    let approvalItems: [DecisionCardItem] = relay.approvals
      .filter { DecisionAsk.docks($0) }
      .map { approval in
        var options: [DecisionCardOption] = [
          DecisionCardOption(
            id: "\(approval.id)-allow",
            title: approval.button,
            detail: approval.app ?? approval.site,
            isRecommended: true
          ) {
            approval.answer(.yes)
            AffectAnnouncement.post("Approved \(approval.title)")
          }
        ]
        if let grants = approval.grants {
          if grants.offersTask {
            options.append(
              DecisionCardOption(
                id: "\(approval.id)-task",
                title: "Allow for this task",
                detail: grants.site,
                isRecommended: false
              ) {
                grants.forTask()
                approval.answer(.yes)
              }
            )
          }
          options.append(
            DecisionCardOption(
              id: "\(approval.id)-always",
              title: grants.alwaysTitle ?? "Always allow on \(grants.site)",
              detail: grants.alwaysHelp,
              isRecommended: false
            ) {
              grants.always()
              approval.answer(.yes)
            }
          )
        }
        options.append(
          DecisionCardOption(
            id: "\(approval.id)-decline",
            title: approval.decline,
            detail: nil,
            isRecommended: false
          ) {
            approval.answer(.no)
            AffectAnnouncement.post("Declined \(approval.title)")
          }
        )
        return DecisionCardItem(
          id: "approval:\(approval.id)",
          sourceTitle: approval.app ?? approval.site ?? "Approval",
          question: approval.title,
          options: Array(options.prefix(5)),
          askedAt: approval.askedAt,
          submitFreeText: nil
        )
      }

    return (formItems + approvalItems).sorted { $0.askedAt < $1.askedAt }
  }

  private static func parseChoice(_ choice: String, index: Int) -> (title: String, detail: String?, recommended: Bool) {
    let split = RelayAsk.split(choice)
    var title = split.title
    var recommended = false
    let markers = ["(Recommended)", "(recommended)", "[Recommended]"]
    for marker in markers {
      if title.contains(marker) {
        title = title.replacingOccurrences(of: marker, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        recommended = true
      }
    }
    if !recommended, index == 0, split.detail != nil {
      recommended = false
    }
    return (title, split.detail, recommended)
  }
}

/// Above-composer multi-option Decision Card:
/// - 3 to 5 numbered options (with recommended badge when present)
/// - 1–5 number keys answer immediately, ↑/↓ move selection, Return submits
/// - Free-text row at bottom
/// - Esc folds to "N decisions waiting · Show" with pager
struct DecisionCardView: View {
  @ObservedObject var relay: RelayOrchestrator
  let focusComposer: () -> Void

  @State private var index = 0
  @State private var selected = 0
  @State private var folded = false
  @State private var freeText = ""
  @FocusState private var keysFocused: Bool
  @FocusState private var textFocused: Bool

  @Environment(\.palette) private var p
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.sereinReducedEffects) private var previewReducedEffects

  private var reduceMotion: Bool { systemReduceMotion || previewReducedEffects }
  private var motion: Animation? { reduceMotion ? nil : AffectMotion.fade }

  private var items: [DecisionCardItem] {
    DecisionCardItem.items(from: relay)
  }

  var body: some View {
    let all = items
    let pos = min(index, max(all.count - 1, 0))
    Group {
      if !all.isEmpty {
        if folded {
          foldedBar(count: all.count, position: pos)
        } else {
          expandedCard(all[pos], position: pos, count: all.count)
        }
      }
    }
    .animation(motion, value: folded)
    .animation(motion, value: all.map(\.id))
    .onChange(of: all.map(\.id)) { old, new in
      index = min(index, max(new.count - 1, 0))
      selected = 0
      freeText = ""
      if !Set(new).subtracting(old).isEmpty {
        folded = false
        keysFocused = true
      }
      if new.isEmpty, keysFocused || textFocused {
        focusComposer()
      }
    }
  }

  // MARK: - Folded Bar

  private func foldedBar(count: Int, position: Int) -> some View {
    let label = count == 1 ? "1 decision waiting" : "\(count) decisions waiting"
    return HStack(spacing: 8) {
      Circle()
        .fill(p.warning)
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)

      Button {
        withAnimation(motion) { folded = false }
        keysFocused = true
      } label: {
        HStack(spacing: 5) {
          Text(verbatim: label)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
          Text("·")
            .foregroundStyle(p.faint)
          Text("Show")
            .font(UIStyle.font(12, weight: .medium))
            .foregroundStyle(p.accent)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())

      Spacer(minLength: 4)

      if count > 1 {
        pagerControls(position: position, count: count)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(p.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(p.borderStrong, lineWidth: UIStyle.hairline)
    )
    .padding(.horizontal, 16)
    .padding(.top, 8)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(label). Show")
  }

  // MARK: - Expanded Card

  private func expandedCard(_ item: DecisionCardItem, position: Int, count: Int) -> some View {
    let options = Array(item.options.prefix(5))
    return VStack(alignment: .leading, spacing: 8) {
      headerRow(item: item, position: position, count: count)

      Text(verbatim: item.question)
        .font(UIStyle.font(13.5, weight: .semibold))
        .foregroundStyle(p.ink)
        .fixedSize(horizontal: false, vertical: true)

      VStack(spacing: 3) {
        ForEach(Array(options.enumerated()), id: \.element.id) { idx, option in
          optionRow(option, number: idx + 1, isSelected: !textFocused && selected == idx) {
            selected = idx
            option.pick()
          }
        }
        if item.submitFreeText != nil {
          freeTextRow(item: item, number: options.count + 1)
        }
      }
    }
    .padding(12)
    .background(p.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(p.borderStrong, lineWidth: UIStyle.hairline)
    )
    .shadow(color: p.cardShadow, radius: 8, y: 3)
    .padding(.horizontal, 16)
    .padding(.top, 8)
    .focusable()
    .focusEffectDisabled()
    .focused($keysFocused)
    .onKeyPress(characters: .decimalDigits, phases: .down) { press in
      guard !textFocused, let digit = Int(press.characters), digit >= 1 else { return .ignored }
      if digit <= options.count, digit <= 5 {
        selected = digit - 1
        options[digit - 1].pick()
        return .handled
      }
      if digit == options.count + 1, item.submitFreeText != nil {
        textFocused = true
        return .handled
      }
      return .ignored
    }
    .onKeyPress(.upArrow) {
      guard !options.isEmpty else { return .ignored }
      if textFocused {
        textFocused = false
        selected = options.count - 1
      } else {
        selected = max(selected - 1, 0)
      }
      return .handled
    }
    .onKeyPress(.downArrow) {
      guard !options.isEmpty else { return .ignored }
      if textFocused { return .ignored }
      if selected + 1 < options.count {
        selected += 1
      } else if item.submitFreeText != nil {
        textFocused = true
      }
      return .handled
    }
    .onKeyPress(.return) {
      guard !textFocused, options.indices.contains(selected) else { return .ignored }
      options[selected].pick()
      return .handled
    }
    .onExitCommand {
      if textFocused {
        textFocused = false
        keysFocused = true
      } else {
        withAnimation(motion) { folded = true }
      }
    }
    .onAppear {
      keysFocused = true
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Decision needed: \(item.question)")
  }

  private func headerRow(item: DecisionCardItem, position: Int, count: Int) -> some View {
    HStack(spacing: 8) {
      Text("Needs you")
        .font(UIStyle.font(10.5, weight: .semibold))
        .foregroundStyle(p.warning)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(p.warning.opacity(0.12), in: Capsule())

      Text(verbatim: item.sourceTitle)
        .font(AssistantType.meta)
        .foregroundStyle(p.secondary)
        .lineLimit(1)

      Spacer(minLength: 4)

      if count > 1 {
        pagerControls(position: position, count: count)
      }

      Button {
        withAnimation(motion) { folded = true }
      } label: {
        Text("Esc")
          .font(AssistantType.figures)
          .foregroundStyle(p.faint)
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .background(p.track, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
      }
      .buttonStyle(AssistantPressStyle())
      .help("Fold decision card (Esc)")
    }
  }

  private func pagerControls(position: Int, count: Int) -> some View {
    HStack(spacing: 4) {
      Button {
        index = (position - 1 + count) % count
        selected = 0
      } label: {
        InterfaceIcon(systemName: "chevron.left", size: 10)
          .foregroundStyle(p.secondary)
          .frame(width: 20, height: 20)
          .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())
      .help("Previous decision")

      Text("\(position + 1)/\(count)")
        .font(AssistantType.figures)
        .foregroundStyle(p.secondary)

      Button {
        index = (position + 1) % count
        selected = 0
      } label: {
        InterfaceIcon(systemName: "chevron.right", size: 10)
          .foregroundStyle(p.secondary)
          .frame(width: 20, height: 20)
          .contentShape(Rectangle())
      }
      .buttonStyle(AssistantPressStyle())
      .help("Next decision")
    }
  }

  private func optionRow(
    _ option: DecisionCardOption,
    number: Int,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("\(number)")
          .font(AssistantType.figures)
          .foregroundStyle(isSelected ? p.accent : p.faint)
          .frame(width: 16, alignment: .center)

        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text(verbatim: option.title)
              .font(UIStyle.font(12.5, weight: isSelected ? .semibold : .medium))
              .foregroundStyle(p.ink)
              .lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
            if option.isRecommended {
              Text("Recommended")
                .font(UIStyle.font(10, weight: .semibold))
                .foregroundStyle(p.accent)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(p.accent.opacity(0.12), in: Capsule())
            }
          }
          if let detail = option.detail, !detail.isEmpty {
            Text(verbatim: detail)
              .font(AssistantType.meta)
              .foregroundStyle(p.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background(
        isSelected ? p.hover : p.track.opacity(0.65),
        in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous)
          .strokeBorder(isSelected ? p.accent.opacity(0.45) : Color.clear, lineWidth: UIStyle.hairline)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(AssistantPressStyle())
  }

  private func freeTextRow(item: DecisionCardItem, number: Int) -> some View {
    HStack(spacing: 8) {
      Text("\(number)")
        .font(AssistantType.figures)
        .foregroundStyle(textFocused ? p.accent : p.faint)
        .frame(width: 16, alignment: .center)

      TextField("Type another answer…", text: $freeText)
        .textFieldStyle(.plain)
        .font(AssistantType.body)
        .foregroundStyle(p.ink)
        .focused($textFocused)
        .onSubmit {
          item.submitFreeText?(freeText)
          freeText = ""
          textFocused = false
        }

      if !freeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Button {
          item.submitFreeText?(freeText)
          freeText = ""
          textFocused = false
        } label: {
          InterfaceIcon(systemName: "arrow.up.circle.fill", size: 15)
            .foregroundStyle(p.accent)
        }
        .buttonStyle(AssistantPressStyle())
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(
      textFocused ? p.hover : p.track.opacity(0.45),
      in: RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: UIStyle.rowRadius, style: .continuous)
        .strokeBorder(textFocused ? p.accent.opacity(0.45) : Color.clear, lineWidth: UIStyle.hairline)
    )
  }
}

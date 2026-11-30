import SereinCore
import SwiftUI

/// Right-pane 4-tab inspector for a swarm's plan, collaboration board, members, and agent tree.
struct SwarmBoardPage: View {
  enum Tab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case board = "Board"
    case members = "Members"
    case graph = "Graph"
    var id: String { rawValue }
  }

  let link: SwarmLink
  @ObservedObject var agent: AgentModel
  let library: Library

  @ObservedObject private var boards = SwarmBoards.shared
  @Environment(\.palette) private var p
  @Environment(\.reducesMotion) private var reduceMotion

  @State private var selectedTab: Tab = .overview
  @State private var picked: String?
  @State private var draft = ""
  @State private var searchQuery = ""
  @State private var memberFilter: String? = nil
  @State private var isAtBottom = true
  @State private var collapsedNodes: Set<String> = []
  @State private var reasonPopoverMember: String? = nil
  @State private var sentHistory: [String] = []
  @State private var historyIndex: Int? = nil

  var body: some View {
    let board: SwarmBoard? = boards.board(link, library: library)
    let showsGraph = Self.showsGraphTab(board)

    VStack(spacing: 0) {
      header(board)
      if let board {
        tabBar(showsGraph: showsGraph)
        Divider().overlay(p.line)
        tabContent(board)
      } else {
        Divider().overlay(p.line)
        Text("This board is no longer saved.")
          .font(AssistantType.body)
          .foregroundStyle(p.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background(p.card)
    .onAppear {
      if picked == nil { picked = board.flatMap(Self.firstWorking) }
    }
    .onChange(of: showsGraph) { _, available in
      if !available && selectedTab == .graph {
        selectedTab = .overview
      }
    }
  }

  // MARK: - Header & Tabs

  private func header(_ board: SwarmBoard?) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: board?.countLine ?? "Swarm")
          .font(AssistantType.title)
          .foregroundStyle(p.ink)
          .lineLimit(1)
        if let goal = board?.goal, !goal.isEmpty {
          Text(verbatim: goal)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      Spacer(minLength: 8)
      Button {
        boards.open = nil
      } label: {
        InterfaceIcon(systemName: "xmark")
      }
      .buttonStyle(QuietButton())
      .keyboardShortcut(.cancelAction)
      .accessibilityLabel("Close the swarm board")
    }
    .padding(.horizontal, 14)
    .padding(.top, 12)
    .padding(.bottom, 8)
  }

  private func tabBar(showsGraph: Bool) -> some View {
    let visibleTabs = Tab.allCases.filter { $0 != .graph || showsGraph }
    return HStack(spacing: 4) {
      ForEach(visibleTabs) { tab in
        let active = selectedTab == tab
        Button {
          withAnimation(reduceMotion ? nil : AffectMotion.hover) {
            selectedTab = tab
          }
        } label: {
          Text(tab.rawValue)
            .font(AssistantType.meta)
            .foregroundStyle(active ? p.ink : p.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(active ? p.selected : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(AssistantPressStyle())
        .accessibilityAddTraits(active ? .isSelected : [])
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 14)
    .padding(.bottom, 8)
  }

  @ViewBuilder
  private func tabContent(_ board: SwarmBoard) -> some View {
    switch selectedTab {
    case .overview:
      overviewTab(board)
    case .board:
      boardTab(board)
    case .members:
      membersTab(board)
    case .graph:
      graphTab(board)
    }
  }

  // MARK: - Overview Tab

  private func overviewTab(_ board: SwarmBoard) -> some View {
    let workers = Self.workers(in: board)
    let runningCount = workers.filter { $0.state == .working || $0.state == .retrying }.count
    let isSettled = board.finished || (!workers.isEmpty && workers.allSatisfy(\.state.settled))
    let progress = board.plan?.overallProgress ?? (done: board.settledBots, total: board.bots)

    return ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        // GOAL card
        VStack(alignment: .leading, spacing: 4) {
          Text("GOAL")
            .font(UIStyle.micro)
            .foregroundStyle(p.faint)
          Text(verbatim: board.plan?.goal.title ?? (board.goal.isEmpty ? "Swarm run" : board.goal))
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .fixedSize(horizontal: false, vertical: true)
          if let line = board.plan?.goal.line, !line.isEmpty, line != board.plan?.goal.title {
            Text(verbatim: line)
              .font(AssistantType.meta)
              .foregroundStyle(p.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        // Running card
        HStack(spacing: 10) {
          ThinkingLoader(settled: isSettled, size: 14, color: isSettled ? p.success : p.accent)
          HStack(spacing: 0) {
            Text(isSettled ? "Completed " : "Running ")
            Text("\(isSettled ? progress.done : runningCount)")
              .contentTransition(.numericText())
              .animation(reduceMotion ? nil : AffectMotion.numberRoll, value: isSettled ? progress.done : runningCount)
          }
          .font(AssistantType.name)
          .foregroundStyle(p.ink)
          Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        // X of Y tasks done bar
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 0) {
            Text("\(progress.done)")
              .contentTransition(.numericText())
              .animation(reduceMotion ? nil : AffectMotion.numberRoll, value: progress.done)
            Text(" of \(progress.total) tasks done")
          }
          .font(AssistantType.meta)
          .foregroundStyle(p.secondary)

          progressBar(done: progress.done, total: progress.total, height: 6)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        // Thread rows
        if let plan = board.plan, !plan.threads.isEmpty {
          VStack(alignment: .leading, spacing: 8) {
            Text("THREADS")
              .font(UIStyle.micro)
              .foregroundStyle(p.faint)
              .padding(.horizontal, 2)

            ForEach(plan.threads, id: \.id) { thread in
              let tp = plan.progress(for: thread)
              Button {
                selectedTab = .board
              } label: {
                VStack(alignment: .leading, spacing: 6) {
                  HStack(spacing: 8) {
                    Text(verbatim: thread.title)
                      .font(AssistantType.name)
                      .foregroundStyle(p.ink)
                      .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(verbatim: "\(tp.done)/\(tp.total) ›")
                      .font(AssistantType.figures)
                      .foregroundStyle(p.secondary)
                  }
                  progressBar(done: tp.done, total: tp.total, height: 3)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
              }
              .buttonStyle(AssistantPressStyle())
            }
          }
        }
      }
      .padding(14)
    }
  }

  private func progressBar(done: Int, total: Int, height: CGFloat) -> some View {
    let fraction = total > 0 ? min(1, max(0, Double(done) / Double(total))) : 0
    return GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule()
          .fill(p.track)
        Capsule()
          .fill(p.accent)
          .frame(width: geo.size.width * fraction)
          .animation(reduceMotion ? nil : AffectMotion.move, value: fraction)
      }
    }
    .frame(height: height)
  }

  // MARK: - Board Tab (Collaboration Stream)

  private func boardTab(_ board: SwarmBoard) -> some View {
    let members = Self.rows(board).map(\.member)
    return VStack(spacing: 0) {
      boardFilterBar(members: members)
      Divider().overlay(p.line)
      boardStream(board)
      Divider().overlay(p.line)
      composer(board, members: members)
    }
  }

  private func boardFilterBar(members: [SwarmBoard.Member]) -> some View {
    VStack(spacing: 8) {
      HStack(spacing: 6) {
        InterfaceIcon(systemName: "magnifyingglass", size: 12)
          .foregroundStyle(p.faint)
        TextField("Search posts", text: $searchQuery)
          .textFieldStyle(.plain)
          .font(AssistantType.meta)
        if !searchQuery.isEmpty {
          Button {
            searchQuery = ""
          } label: {
            InterfaceIcon(systemName: "xmark.circle.fill", size: 12)
              .foregroundStyle(p.faint)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Clear search")
        }
      }
      .padding(.horizontal, 10)
      .frame(height: 28)
      .background(p.track, in: Capsule())

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          filterChip(title: "Everyone", active: memberFilter == nil) {
            memberFilter = nil
          }
          ForEach(members, id: \.name) { member in
            filterChip(title: member.name, active: memberFilter == member.name) {
              memberFilter = (memberFilter == member.name) ? nil : member.name
            }
          }
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private func filterChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(verbatim: title)
        .font(AssistantType.meta)
        .foregroundStyle(active ? p.ink : p.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(active ? p.selected : p.track, in: Capsule())
    }
    .buttonStyle(AssistantPressStyle())
  }

  private func boardStream(_ board: SwarmBoard) -> some View {
    let filterKey = "\(memberFilter ?? "")|\(searchQuery)"
    return ScrollViewReader { proxy in
      ZStack(alignment: .bottomTrailing) {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(board.posts, id: \.seq) { post in
              let matches = postMatchesFilter(post)
              postCard(post)
                .id(post.seq)
                .opacity(matches ? 1.0 : 0.22)
                .animation(reduceMotion ? nil : AffectMotion.fade, value: filterKey)
            }
            Color.clear
              .frame(height: 1)
              .id("board-bottom")
              .onAppear { isAtBottom = true }
              .onDisappear { isAtBottom = false }
          }
          .padding(14)
        }
        .environment(\.openURL, OpenURLAction { url in
          guard url.scheme == "swarm-post", let seq = Int(url.host ?? "") else { return .systemAction }
          withAnimation(reduceMotion ? nil : AffectMotion.move) {
            proxy.scrollTo(seq, anchor: .top)
          }
          return .handled
        })
        .onAppear { proxy.scrollTo("board-bottom", anchor: .bottom) }
        .onChange(of: board.posts.count) { _, _ in
          if isAtBottom {
            withAnimation(reduceMotion ? nil : AffectMotion.move) {
              proxy.scrollTo("board-bottom", anchor: .bottom)
            }
          }
        }

        if !isAtBottom && !board.posts.isEmpty {
          Button {
            withAnimation(reduceMotion ? nil : AffectMotion.move) {
              proxy.scrollTo("board-bottom", anchor: .bottom)
            }
          } label: {
            Text("↓ Latest")
              .font(AssistantType.meta)
              .foregroundStyle(p.ink)
              .padding(.horizontal, 10)
              .padding(.vertical, 5)
              .background(p.raised, in: Capsule())
              .overlay(Capsule().strokeBorder(p.line, lineWidth: 1))
          }
          .buttonStyle(AssistantPressStyle())
          .padding(12)
          .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
      }
    }
  }

  private func postMatchesFilter(_ post: SwarmPost) -> Bool {
    if let memberFilter {
      let lower = memberFilter.lowercased()
      let authorMatch = post.author.lowercased() == lower
      let mentionMatch = post.mentions.contains { $0.lowercased() == lower }
      if !authorMatch && !mentionMatch { return false }
    }
    let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    if !q.isEmpty {
      let inText = post.text.localizedCaseInsensitiveContains(q)
      let inAuthor = post.author.localizedCaseInsensitiveContains(q)
      if !inText && !inAuthor { return false }
    }
    return true
  }

  private func postCard(_ post: SwarmPost) -> some View {
    let isBrief = post.kind == .brief
    let isStall = post.kind == .stall

    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text(verbatim: post.author == "you" ? "You" : post.author)
          .font(AssistantType.name)
          .foregroundStyle(p.ink)

        if isStall {
          Text("Needs you")
            .font(UIStyle.micro)
            .foregroundStyle(p.warning)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(p.warning.opacity(0.14), in: Capsule())
        }

        Spacer(minLength: 6)

        Text(verbatim: "#\(post.seq)")
          .font(AssistantType.figures)
          .foregroundStyle(p.faint)
      }

      if !post.mentions.isEmpty {
        HStack(spacing: 4) {
          ForEach(post.mentions, id: \.self) { mention in
            Text(verbatim: "@\(mention)")
              .font(UIStyle.micro)
              .foregroundStyle(p.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(p.track, in: Capsule())
          }
        }
      }

      if isBrief {
        HStack(alignment: .top, spacing: 8) {
          RoundedRectangle(cornerRadius: 1.5)
            .fill(p.accent.opacity(0.6))
            .frame(width: 3)
          Text(Self.linked(post.text))
            .font(AssistantType.body)
            .foregroundStyle(p.ink)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.track, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      } else {
        Text(Self.linked(post.text))
          .font(AssistantType.body)
          .foregroundStyle(p.ink)
          .lineSpacing(3)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(post.author == "you" ? p.bubble : p.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }

  /// The message's words with every `#seq` made a link to that message. Plain text otherwise.
  static func linked(_ text: String) -> AttributedString {
    var out = AttributedString(text)
    guard let regex = try? NSRegularExpression(pattern: #"#(\d+)"#) else { return out }
    let ns = text as NSString
    for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      guard let range = Range(match.range, in: text),
        let lower = AttributedString.Index(range.lowerBound, within: out),
        let upper = AttributedString.Index(range.upperBound, within: out)
      else { continue }
      out[lower..<upper].link = URL(string: "swarm-post://\(ns.substring(with: match.range(at: 1)))")
    }
    return out
  }

  private func composer(_ board: SwarmBoard, members: [SwarmBoard.Member]) -> some View {
    let targets = members.map(\.name)
    let to: String = picked ?? board.lead?.name ?? targets.first ?? "coordinator"
    let open: Bool = !board.finished

    return VStack(spacing: 8) {
      HStack(spacing: 8) {
        Menu {
          ForEach(targets, id: \.self) { name in
            Button("@\(name)") {
              picked = name
            }
          }
        } label: {
          HStack(spacing: 3) {
            Text(verbatim: "@\(to)")
              .font(AssistantType.name)
              .foregroundStyle(p.ink)
              .lineLimit(1)
            InterfaceIcon(systemName: "chevron.down", size: 9)
              .foregroundStyle(p.secondary)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
          .background(p.track, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Pick recipient, currently @\(to)")

        TextField(open ? "Message @\(to)…" : "This swarm has ended", text: $draft)
          .textFieldStyle(.plain)
          .font(AssistantType.body)
          .padding(.horizontal, 10)
          .frame(height: 30)
          .background(p.track, in: Capsule())
          .onSubmit { send(to) }
          .onKeyPress(.upArrow) {
            handleArrow(direction: -1, targets: targets, current: to)
          }
          .onKeyPress(.downArrow) {
            handleArrow(direction: 1, targets: targets, current: to)
          }
          .disabled(!open)
          .accessibilityLabel("Message to \(to)")
      }

      HStack(spacing: 8) {
        Spacer(minLength: 0)
        Button("Stop") {
          Task { await boards.stop(link, member: to, agent: agent) }
        }
        .buttonStyle(QuietButton())
        .disabled(!open || board.members[to]?.state.settled != false)
        .accessibilityLabel("Stop \(to)")

        Button("Send") { send(to) }
          .buttonStyle(QuietButton(bordered: true))
          .disabled(!open || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .accessibilityLabel("Send to \(to)")
      }
    }
    .padding(12)
  }

  private func handleArrow(direction: Int, targets: [String], current: String) -> KeyPress.Result {
    if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !targets.isEmpty {
      if let idx = targets.firstIndex(of: current) {
        let next = (idx + direction + targets.count) % targets.count
        picked = targets[next]
        return .handled
      }
    }
    guard !sentHistory.isEmpty else { return .ignored }
    if direction < 0 {
      let nextIdx = historyIndex.map { max(0, $0 - 1) } ?? (sentHistory.count - 1)
      historyIndex = nextIdx
      draft = sentHistory[nextIdx]
      return .handled
    } else if let idx = historyIndex {
      if idx + 1 < sentHistory.count {
        historyIndex = idx + 1
        draft = sentHistory[idx + 1]
      } else {
        historyIndex = nil
        draft = ""
      }
      return .handled
    }
    return .ignored
  }

  private func send(_ to: String) {
    let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !words.isEmpty else { return }
    sentHistory.append(words)
    historyIndex = nil
    draft = ""
    Task { await boards.tell(link, member: to, words: words, agent: agent) }
  }

  // MARK: - Members Tab

  private func membersTab(_ board: SwarmBoard) -> some View {
    let ordered = Self.rows(board).map(\.member)
    let active = ordered.filter { $0.state == .working || $0.state == .retrying }
    let standingBy = ordered.filter { $0.state == .waiting || $0.state == .stalled }
    let retired = ordered.filter { $0.state == .done || $0.state == .stopped }

    return ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        if !active.isEmpty {
          memberSection(title: "Active", members: active, board: board, dimmed: false)
        }
        if !standingBy.isEmpty {
          memberSection(title: "Standing by", members: standingBy, board: board, dimmed: false)
        }
        if !retired.isEmpty {
          memberSection(title: "Retired", members: retired, board: board, dimmed: true)
        }
      }
      .padding(14)
    }
  }

  private func memberSection(title: String, members: [SwarmBoard.Member], board: SwarmBoard, dimmed: Bool) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title.uppercased())
        .font(UIStyle.micro)
        .foregroundStyle(p.faint)
        .padding(.horizontal, 2)

      VStack(spacing: 6) {
        ForEach(members, id: \.name) { member in
          let lastPost = board.posts.last { $0.author == member.name }?.text
          let oneLiner = lastPost ?? member.task ?? ""
          HStack(alignment: .top, spacing: 8) {
            Circle()
              .fill(color(member.state))
              .frame(width: 8, height: 8)
              .padding(.top, 4)

            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                Text(verbatim: member.name)
                  .font(AssistantType.name)
                  .foregroundStyle(p.ink)
                  .lineLimit(1)
                if let model = member.model ?? member.agent, !model.isEmpty {
                  Text(verbatim: model)
                    .font(AssistantType.meta)
                    .foregroundStyle(p.faint)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(verbatim: member.state.rawValue)
                  .font(UIStyle.micro)
                  .foregroundStyle(color(member.state))
              }
              if !oneLiner.isEmpty {
                Text(verbatim: oneLiner)
                  .font(AssistantType.meta)
                  .foregroundStyle(p.secondary)
                  .lineLimit(1)
                  .truncationMode(.tail)
              }
            }
          }
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(p.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          .opacity(dimmed ? 0.5 : 1.0)
        }
      }
    }
  }

  // MARK: - Graph Tab (Agent Tree)

  private func graphTab(_ board: SwarmBoard) -> some View {
    let visibleRows = visibleGraphRows(board)
    return TimelineView(.periodic(from: Date(), by: 1.0)) { timeline in
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(visibleRows, id: \.member.name) { row in
            graphCard(row: row, board: board, now: timeline.date)
          }
        }
        .padding(14)
      }
    }
  }

  private func visibleGraphRows(_ board: SwarmBoard) -> [Row] {
    var out: [Row] = []
    func walk(_ member: SwarmBoard.Member, _ depth: Int) {
      out.append(Row(member: member, depth: depth))
      guard !collapsedNodes.contains(member.name) else { return }
      for child in board.children(of: member.name) {
        walk(child, depth + 1)
      }
    }
    if let lead = board.lead {
      walk(lead, 0)
    }
    return out
  }

  private func graphCard(row: Row, board: SwarmBoard, now: Date) -> some View {
    let member = row.member
    let children = board.children(of: member.name)
    let isCollapsed = collapsedNodes.contains(member.name)
    let isMuted = member.state == .waiting || member.state == .stopped
    let hasReason = member.state == .stalled || member.state == .retrying || member.reason != nil
    let elapsed = board.branchElapsed(for: member.name, now: now)
    let cost = board.branchCost(for: member.name)

    return HStack(alignment: .top, spacing: 0) {
      if row.depth > 0 {
        HStack(spacing: 0) {
          Color.clear.frame(width: CGFloat(max(0, row.depth - 1)) * 14)
          Rectangle()
            .fill(p.line)
            .frame(width: 1)
            .padding(.leading, 6)
          Rectangle()
            .fill(p.line)
            .frame(width: 8, height: 1)
            .padding(.top, 16)
        }
        .padding(.trailing, 6)
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          if !children.isEmpty {
            Button {
              withAnimation(reduceMotion ? nil : AffectMotion.hover) {
                if isCollapsed {
                  collapsedNodes.remove(member.name)
                } else {
                  collapsedNodes.insert(member.name)
                }
              }
            } label: {
              InterfaceIcon(systemName: isCollapsed ? "chevron.right" : "chevron.down", size: 9)
                .foregroundStyle(p.secondary)
                .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isCollapsed ? "Expand \(member.name)" : "Collapse \(member.name)")
          }

          Text(verbatim: member.name)
            .font(AssistantType.name)
            .foregroundStyle(p.ink)
            .lineLimit(1)

          if let model = member.model ?? member.agent, !model.isEmpty {
            Text(verbatim: model)
              .font(UIStyle.micro)
              .foregroundStyle(p.faint)
              .lineLimit(1)
          }

          Spacer(minLength: 4)

          Text(verbatim: member.state == .stalled ? "needs you" : member.state.rawValue)
            .font(UIStyle.micro)
            .foregroundStyle(color(member.state))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color(member.state).opacity(0.14), in: Capsule())
        }

        if let task = member.task, !task.isEmpty {
          Text(verbatim: task)
            .font(AssistantType.meta)
            .foregroundStyle(p.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }

        HStack(spacing: 8) {
          Text(verbatim: SwarmChatCard.formatDuration(elapsed))
            .font(AssistantType.figures)
            .monospacedDigit()
            .foregroundStyle(p.faint)

          if let cost {
            Text(verbatim: String(format: "$%.2f", cost))
              .font(AssistantType.figures)
              .monospacedDigit()
              .foregroundStyle(p.faint)
          }

          if member.attempts > 1 {
            Text(verbatim: "Retry #\(member.attempts)")
              .font(UIStyle.micro)
              .foregroundStyle(p.warning)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(p.warning.opacity(0.14), in: Capsule())
          }

          Spacer(minLength: 0)

          if hasReason {
            Button {
              reasonPopoverMember = (reasonPopoverMember == member.name) ? nil : member.name
            } label: {
              Text("Why?")
                .font(UIStyle.micro)
                .foregroundStyle(p.warning)
            }
            .buttonStyle(.plain)
            .popover(isPresented: Binding(
              get: { reasonPopoverMember == member.name },
              set: { if !$0 { reasonPopoverMember = nil } }
            )) {
              VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: member.name)
                  .font(AssistantType.name)
                  .foregroundStyle(p.ink)
                Text(verbatim: member.reason ?? "Waiting on usage limit or input.")
                  .font(AssistantType.meta)
                  .foregroundStyle(p.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
              .padding(12)
              .frame(width: 240, alignment: .leading)
            }
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(p.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(member.attempts > 1 ? p.warning.opacity(0.35) : p.line, lineWidth: 1)
      )
      .opacity(isMuted ? 0.62 : 1.0)
      .contentShape(Rectangle())
      .onTapGesture {
        if hasReason {
          reasonPopoverMember = (reasonPopoverMember == member.name) ? nil : member.name
        }
      }
    }
  }

  // MARK: - Tree & Helpers

  struct Row {
    var member: SwarmBoard.Member
    var depth: Int
  }

  /// The lead, then each bot under the one that started it, depth first, in seating order.
  static func rows(_ board: SwarmBoard) -> [Row] {
    var out: [Row] = []
    func walk(_ member: SwarmBoard.Member, _ depth: Int) {
      out.append(Row(member: member, depth: depth))
      for child in board.children(of: member.name) { walk(child, depth + 1) }
    }
    if let lead = board.lead { walk(lead, 0) }
    return out
  }

  private static func showsGraphTab(_ board: SwarmBoard?) -> Bool {
    guard let board else { return false }
    let leadName = board.lead?.name
    return board.members.values.contains { $0.parent != nil && $0.parent != leadName }
  }

  private static func workers(in board: SwarmBoard) -> [SwarmBoard.Member] {
    board.members.values
      .filter { $0.parent != nil || $0.role != .coordinator }
      .sorted { $0.joined < $1.joined }
  }

  private static func firstWorking(_ board: SwarmBoard) -> String? {
    let rows = rows(board)
    return (rows.first { $0.depth > 0 && $0.member.state == .working } ?? rows.first)?.member.name
  }

  private func color(_ state: SwarmMemberState) -> Color {
    switch state {
    case .working: return p.accent
    case .waiting: return p.faint
    case .stalled, .retrying: return p.warning
    case .done: return p.success
    case .stopped: return p.danger
    }
  }
}

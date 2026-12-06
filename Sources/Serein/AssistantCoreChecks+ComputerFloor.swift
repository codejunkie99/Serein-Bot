#if DEBUG
import SereinCore

extension AssistantCoreChecks {
  static func computerCheckout(_ check: Check) throws {
    for layout in ["document", "panel", "separate panels"] {
      for (labels, pays) in [(["USD", "19.99"], true), (["19.99", "€"], true),
                             (["Total USD", "", "19.99"], true),
                             (["Step 3", "Try it free"], false), (["Step 3 Try it free"], false)] {
        var rows: [DriverCalls.Row] = []
        func add(_ role: String, _ label: String, parent: Int?) -> Int {
          let i = rows.count
          rows.append(.init(depth: parent.map { rows[$0].depth + 1 } ?? 0, role: role, label: label,
                            frame: nil, index: i, parent: parent))
          return i
        }
        let document = add("document", "", parent: nil)
        let group = layout == "panel" ? add("panel", "", parent: document) : document
        for label in labels {
          let holder = layout == "separate panels" ? add("panel", "", parent: group) : group
          _ = add("label", label, parent: holder)
        }
        let button = add("push button", "Continue", parent: document)
        let read = FreshRead(pid: 1, window: 1, rows: rows, cut: false)
        let stop = BoxFloor.judge(press: button, in: read)?.stop
        try check(stop == (pays ? .askPerson(.pay) : nil), "Checkout press with \(labels) under \(layout)")
      }
    }
    // An invoice opened to read shows a price: its Close pays nothing, as Cancel pays nothing;
    // Pay, an unknown press and a Close that names a price still ask.
    for (label, asks) in [("Close", false), ("close.", false), ("Dismiss", false), ("Close Document", false), ("Close attachment", false), ("Close print preview", false), ("Close order", true), ("Close the deal now", true),
                          ("Pay now", true), ("Continue", true), ("Close and pay", true), ("Close $275.00", true)] {
      let rows: [DriverCalls.Row] = [
        .init(depth: 0, role: "frame", label: "NAR-773.txt", frame: nil, index: 0),
        .init(depth: 1, role: "label", label: "TOTAL DUE $275.00", frame: nil, index: 1, parent: 0),
        .init(depth: 1, role: "push button", label: label, frame: nil, index: 2, parent: 0),
      ]
      let read = FreshRead(pid: 1, window: 1, rows: rows, cut: false)
      try check(read.checkout && (BoxFloor.judge(press: 2, in: read)?.stop == .askPerson(.pay)) == asks,
                "A press on '\(label)' in a window with a price \(asks ? "asks" : "runs")")
    }
    // Offline local bookkeeping (GnuCash, Calc without web page): ledger amounts and accounting
    // verbs run when the read is whole, while secret fields, cut/degraded reads, and web/unknown
    // apps keep every payment and secret guard intact.
    for app in ["gnucash", "GnuCash"] {
      let rows: [DriverCalls.Row] = [
        .init(depth: 0, role: "frame", label: "Accounts Payable - GnuCash", frame: nil, index: 0),
        .init(depth: 1, role: "label", label: "Accounts Payable $1,250.00", frame: nil, index: 1, parent: 0),
        .init(depth: 1, role: "push button", label: "Transfer", frame: nil, index: 2, parent: 0),
        .init(depth: 1, role: "push button", label: "Save", frame: nil, index: 3, parent: 0),
        .init(depth: 1, role: "push button", label: "Pay Invoice", frame: nil, index: 4, parent: 0),
        .init(depth: 1, role: "table cell", label: "$275.00", frame: nil, index: 5, parent: 0),
        .init(depth: 1, role: "entry", label: "Amount", frame: nil, index: 6, parent: 0),
      ]
      let whole = FreshRead(pid: 1, window: 1, rows: rows, cut: false, app: app)
      try check(whole.offlineBook && !whole.pays && !whole.checkout,
                "Whole \(app) ledger window is offlineBook and not a checkout")
      for idx in [2, 3, 4, 5] {
        try check(BoxFloor.judge(press: idx, in: whole) == nil,
                  "\(app) ledger press '\(rows[idx].label)' runs")
      }
      try check(BoxFloor.judge(.key(DriverCalls.KeyPress(key: "Return", modifiers: [])), at: 6, in: whole) == nil,
                "\(app) Return in ledger Amount entry runs")
      let secretRows: [DriverCalls.Row] = [
        .init(depth: 0, role: "frame", label: "GnuCash", frame: nil, index: 0),
        .init(depth: 1, role: "password text", label: "Password", frame: nil, index: 1, parent: 0),
        .init(depth: 1, role: "entry", label: "Card number", frame: nil, index: 2, parent: 0),
      ]
      let secretRead = FreshRead(pid: 1, window: 1, rows: secretRows, cut: false, app: app)
      if case .secureCard(.password, _)? = BoxFloor.judge(.type("secret"), at: 1, in: secretRead)?.stop {} else {
        try check(false, "\(app) Password field still raises secureCard")
      }
      if case .secureCard(.card, _)? = BoxFloor.judge(.type("4242"), at: 2, in: secretRead)?.stop {} else {
        try check(false, "\(app) Card number field still raises secureCard")
      }
      let cutRead = FreshRead(pid: 1, window: 1, rows: rows, cut: true, app: app)
      try check(!cutRead.offlineBook && cutRead.checkout && BoxFloor.judge(press: 3, in: cutRead)?.stop == .askPerson(.pay),
                "Cut \(app) read keeps checkout payment guard")
      let degradedRead = FreshRead(pid: 1, window: 1, rows: rows, cut: false, degraded: true, app: app)
      try check(!degradedRead.offlineBook && BoxFloor.judge(press: 2, in: degradedRead)?.stop == .askPerson(.pay),
                "Degraded \(app) read keeps payment guard")
    }
    let calcRows: [DriverCalls.Row] = [
      .init(depth: 0, role: "frame", label: "payables.ods - LibreOffice Calc", frame: nil, index: 0),
      .init(depth: 1, role: "table", label: "Sheet1", frame: nil, index: 1, parent: 0),
      .init(depth: 1, role: "label", label: "Sum=$275.00", frame: nil, index: 2, parent: 0),
      .init(depth: 1, role: "text", label: "Input line", frame: nil, index: 3, parent: 0),
      .init(depth: 1, role: "push button", label: "Save", frame: nil, index: 4, parent: 0),
    ]
    let calcRead = FreshRead(pid: 1, window: 1, rows: calcRows, cut: false, app: "soffice.bin", grid: true)
    try check(calcRead.offlineBook && !calcRead.pays && BoxFloor.judge(press: 4, in: calcRead) == nil
              && BoxFloor.judge(.key(DriverCalls.KeyPress(key: "Return", modifiers: [])), at: 3, in: calcRead) == nil,
              "LibreOffice Calc sheet with $ sum runs Save and Return")
    let calcWebRows = calcRows + [.init(depth: 1, role: "document web", label: "Checkout", frame: nil, index: 5, parent: 0)]
    let calcWeb = FreshRead(pid: 1, window: 1, rows: calcWebRows, cut: false, app: "soffice.bin")
    try check(!calcWeb.offlineBook && calcWeb.checkout && BoxFloor.judge(press: 4, in: calcWeb)?.stop == .askPerson(.pay),
              "soffice.bin with a web document keeps checkout payment guard")
    for nonBookApp in ["Chromium", ""] {
      let browserRows: [DriverCalls.Row] = [
        .init(depth: 0, role: "frame", label: "Checkout", frame: nil, index: 0),
        .init(depth: 1, role: "label", label: "$275.00", frame: nil, index: 1, parent: 0),
        .init(depth: 1, role: "push button", label: "Transfer", frame: nil, index: 2, parent: 0),
      ]
      let nonBook = FreshRead(pid: 1, window: 1, rows: browserRows, cut: false, app: nonBookApp)
      try check(!nonBook.offlineBook && nonBook.checkout && BoxFloor.judge(press: 2, in: nonBook)?.stop == .askPerson(.pay),
                "App '\(nonBookApp)' keeps checkout payment guard")
    }
  }
  static func computerImageChallenge(_ check: Check) throws {
    for illustration in [true, false] {
      var rows = [DriverCalls.Row(depth: 0, role: "document", label: "", frame: nil, index: 0)]
      if illustration {
        rows.append(.init(depth: 1, role: "article", label: "", frame: nil, index: 1, parent: 0))
      }
      let picture = rows.count
      rows.append(.init(depth: illustration ? 2 : 1, role: "image", label: illustration ? "CAPTCHA example" : "CAPTCHA",
                        frame: nil, index: picture, parent: illustration ? 1 : 0))
      let field = rows.count
      rows.append(.init(depth: 1, role: "entry", label: illustration ? "Feedback" : "Answer",
                        frame: nil, index: field, parent: 0))
      let button = rows.count
      rows.append(.init(depth: 1, role: "push button", label: illustration ? "Send feedback" : "New image",
                        frame: nil, index: button, parent: 0))
      let verify = rows.count
      rows.append(.init(depth: 1, role: "push button", label: "Verify", frame: nil, index: verify, parent: 0))
      let read = FreshRead(pid: 1, window: 1, rows: rows, cut: false)
      for index in [picture, field, button, verify] {
        let stop = BoxFloor.judge(press: index, in: read)?.stop
        try check(stop == (illustration ? nil : .askPerson(.personOnly(.captcha))),
                  "CAPTCHA handoff on \(rows[index].role), illustration=\(illustration)")
      }
    }
    let separateForms: [DriverCalls.Row] = [
      .init(depth: 0, role: "document", label: "", frame: nil, index: 0),
      .init(depth: 1, role: "form", label: "", frame: nil, index: 1, parent: 0),
      .init(depth: 2, role: "image", label: "CAPTCHA", frame: nil, index: 2, parent: 1),
      .init(depth: 1, role: "form", label: "", frame: nil, index: 3, parent: 0),
      .init(depth: 2, role: "entry", label: "Answer", frame: nil, index: 4, parent: 3),
      .init(depth: 2, role: "push button", label: "Verify", frame: nil, index: 5, parent: 3)
    ]
    let read = FreshRead(pid: 1, window: 1, rows: separateForms, cut: false)
    try check(BoxFloor.judge(.type("sample"), at: 4, in: read) == nil && BoxFloor.judge(press: 5, in: read) == nil,
              "A CAPTCHA in another form leaves typing and pressing available")
  }

}
#endif

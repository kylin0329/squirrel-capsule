//
//  SquirrelPanel.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import AppKit

final class SquirrelPanel: NSPanel {
  private let view: SquirrelView
  private let back: NSView
  var inputController: SquirrelInputController?

  var position: NSRect
  private var screenRect: NSRect = .zero
  private var maxHeight: CGFloat = 0

  private var statusMessage: String = ""
  private var statusTimer: Timer?

  private var preedit: String = ""
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var candidates: [String] = .init()
  private var comments: [String] = .init()
  private var labels: [String] = .init()
  private var index: Int = 0
  private var cursorIndex: Int = 0
  private var scrollDirection: CGVector = .zero
  private var scrollTime: Date = .distantPast
  private var page: Int = 0
  private var lastPage: Bool = true
  private var pagingUp: Bool?

  // Capsule grid state: pressing Down expands candidates into an official-style
  // grid regardless of whether the collapsed row overflows.
  private(set) var capsuleExpanded: Bool = false
  // Expanded grid state (Ifboard-style): the highlight is derived live from
  // Rime's menu (page_no * page_size + highlighted) at render time, so it can
  // never go stale; only the visible 5-row window is tracked here.
  private var gridColumns: Int = 1
  private var gridRowWindowStart: Int = 0
  let gridRowsPerScreen = 5
  // Expand/collapse transition: the window frame itself is interpolated
  // (CADisplayLink, one continuous motion) while the content stays pinned to
  // the panel's top edge — a pull-down expand / pull-up collapse.
  private var lastRenderedExpanded: Bool = false
  private var lastPanelFrame: NSRect = .zero
  /// Expand/collapse animation kind for the transition currently in flight.
  private enum MorphKind { case expand, collapse }
  private var transitionKind: MorphKind = .expand
  private var pendingMorphKind: MorphKind?
  /// Render state of the panel just before a collapse. While the window
  /// shrinks, the grid stays on screen and its rows are clipped away from the
  /// bottom; when the morph ends the collapsed row is rendered.
  private struct CollapsePreviewState {
    let attributed: NSAttributedString
    let candidateRanges: [NSRange]
    let hilightedIndex: Int
    let preeditRange: NSRange
    let highlightedPreeditRange: NSRange
    let canPageUp: Bool
    let canPageDown: Bool
    let capsuleDraw: Bool
    let separatorWidth: CGFloat
    let naturalSize: NSSize
    let viewFrame: NSRect
    let textViewFrame: NSRect
    let backFrame: NSRect
    let containerSize: NSSize
    let textInset: NSSize
  }
  private var pendingCollapseState: CollapsePreviewState?
  private var transitionDisplayLink: AnyObject?
  private var transitionStartFrame: NSRect = .zero
  private var transitionTargetFrame: NSRect = .zero
  private var transitionStartDate = Date.distantPast
  /// Height of the layout that stays on screen during the morph — its top edge
  /// is pinned to the window's top so growth reveals rows downward and shrink
  /// clips rows away from the bottom.
  private var transitionNaturalHeight: CGFloat = 0
  init(position: NSRect) {
    self.position = position
    self.view = SquirrelView(frame: position)
    self.back = Self.makeBackgroundView()
    super.init(contentRect: position, styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
    self.level = .init(Int(CGShieldingWindowLevel()))
    self.hasShadow = true
    self.isOpaque = false
    self.backgroundColor = .clear
    back.wantsLayer = true
    back.layer?.mask = view.shape
    // NSGlassEffectView (macOS 26 liquid glass) rounds its own chrome and that
    // rounding — not the drawn background path — defines the panel's visible
    // corners. Keep it in lockstep with the path radius so the glass never
    // sticks out beyond the drawn background at the corners.
    view.panelRadiusHandler = { [weak self] radius in
      guard let self, #available(macOS 26.0, *), let glass = self.back as? NSGlassEffectView else { return }
      if let radius {
        glass.cornerRadius = radius
      }
    }
    let contentView = NSView()
    contentView.wantsLayer = true
    contentView.addSubview(back)
    contentView.addSubview(view)
    contentView.addSubview(view.textView)
    self.contentView = contentView
  }

  var linear: Bool {
    view.currentTheme.linear
  }
  var vertical: Bool {
    view.currentTheme.vertical
  }
  var inlinePreedit: Bool {
    view.currentTheme.inlinePreedit
  }
  var inlineCandidate: Bool {
    view.currentTheme.inlineCandidate
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown:
      let (index, _, pagingUp) =  view.click(at: mousePosition())
      if let pagingUp {
        self.pagingUp = pagingUp
      } else {
        self.pagingUp = nil
      }
      if let index, index >= 0 && index < candidates.count {
        self.index = index
      }
    case .leftMouseUp:
      let (index, preeditIndex, pagingUp) = view.click(at: mousePosition())

      if let pagingUp, pagingUp == self.pagingUp {
        _ = inputController?.page(up: pagingUp)
      } else {
        self.pagingUp = nil
      }
      if let preeditIndex, preeditIndex >= 0 && preeditIndex < preedit.utf16.count {
        if preeditIndex < caretPos {
          _ = inputController?.moveCaret(forward: true)
        } else if preeditIndex > caretPos {
          _ = inputController?.moveCaret(forward: false)
        }
      }
      if let index, index == self.index && index >= 0 && index < candidates.count {
        _ = inputController?.selectCandidate(index)
      }
    case .mouseEntered:
      acceptsMouseMovedEvents = true
    case .mouseExited:
      acceptsMouseMovedEvents = false
      if cursorIndex != index {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
      pagingUp = nil
    case .mouseMoved:
      let (index, _, _) = view.click(at: mousePosition())
      if let index = index, cursorIndex != index && index >= 0 && index < candidates.count {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
    case .scrollWheel:
      if event.phase == .began {
        scrollDirection = .zero
      } else if event.phase == .ended || (event.phase == .init(rawValue: 0) && event.momentumPhase != .init(rawValue: 0)) {
        if abs(scrollDirection.dx) > abs(scrollDirection.dy) && abs(scrollDirection.dx) > 10 {
          _ = inputController?.page(up: (scrollDirection.dx < 0) == vertical)
        } else if abs(scrollDirection.dx) < abs(scrollDirection.dy) && abs(scrollDirection.dy) > 10 {
          _ = inputController?.page(up: scrollDirection.dy > 0)
        }
        scrollDirection = .zero
      } else if event.phase == .init(rawValue: 0) && event.momentumPhase == .init(rawValue: 0) {
        if scrollTime.timeIntervalSinceNow < -1 {
          scrollDirection = .zero
        }
        scrollTime = .now
        if (scrollDirection.dy >= 0 && event.scrollingDeltaY > 0) || (scrollDirection.dy <= 0 && event.scrollingDeltaY < 0) {
          scrollDirection.dy += event.scrollingDeltaY
        } else {
          scrollDirection = .zero
        }
        if abs(scrollDirection.dy) > 10 {
          _ = inputController?.page(up: scrollDirection.dy > 0)
          scrollDirection = .zero
        }
      } else {
        scrollDirection.dx += event.scrollingDeltaX
        scrollDirection.dy += event.scrollingDeltaY
      }
    default:
      break
    }
    super.sendEvent(event)
  }

  func hide() {
    statusTimer?.invalidate()
    statusTimer = nil
    orderOut(nil)
    maxHeight = 0
    capsuleExpanded = false
    gridColumns = 1
    gridRowWindowStart = 0
    cancelMorph()
    pendingMorphKind = nil
    lastPanelFrame = .zero
    lastRenderedExpanded = false
  }

  // Ifboard-style grid navigation: the highlight is always derived live from
  // Rime's menu (global index = pageNo * pageSize + highlighted), so rendering
  // can never lag one keypress behind the engine.

  /// Plain Down: expand into the grid (highlight stays put); while expanded,
  /// move the highlight one row down in the same column. Consumed in capsule mode.
  @discardableResult
  func capsuleDownKey() -> Bool {
    let theme = view.currentTheme
    guard theme.capsuleMode && theme.linear && !theme.vertical, preedit.isEmpty, !candidates.isEmpty else { return false }
    guard let inputController else { return false }
    if !capsuleExpanded {
      capsuleExpanded = true
      gridRowWindowStart = 0
      if let menu = inputController.rimeMenuInfo() {
        gridColumns = menu.pageSize
        gridRowWindowStart = menu.isLastPage ? max(0, menu.pageNo - gridRowsPerScreen + 1) : menu.pageNo
      } else {
        gridRowWindowStart = 0
      }
      update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
             highlighted: index, page: page, lastPage: lastPage, update: false)
      return true
    }
    guard let menu = inputController.rimeMenuInfo() else { return true }
    if menu.isLastPage {
      return true
    }
    let target = menu.pageNo * menu.pageSize + menu.highlighted + menu.pageSize
    _ = inputController.highlightFullCandidate(target)
    return true
  }

  /// Plain Up while expanded: one row up in the same column; on the grid
  /// window's first row it collapses back (Ifboard behavior). Not consumed
  /// when collapsed.
  @discardableResult
  func capsuleUpKey() -> Bool {
    guard capsuleExpanded, let inputController, let menu = inputController.rimeMenuInfo() else { return false }
    let global = menu.pageNo * menu.pageSize + menu.highlighted
    if menu.pageNo <= gridRowWindowStart {
      capsuleExpanded = false
      // KEEP gridColumns/gridRowWindowStart: the collapsed capsule row now
      // renders from the same windowed fetch (unified layout), and preserving
      // the window keeps its column widths identical to the grid's — a
      // seam-free morph. New input re-clamps the window via pageNo.
      // Keep the highlight where the grid left it — the page-relative index
      // straight from the Rime menu.
      self.index = min(max(menu.highlighted, 0), max(0, candidates.count - 1))
      update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
             highlighted: self.index, page: menu.pageNo, lastPage: menu.isLastPage, update: false)
      return true
    }
    let target = global - menu.pageSize
    _ = inputController.highlightFullCandidate(target)
    return true
  }

  /// Plain Left/Right while expanded: move the highlight one cell.
  @discardableResult
  func capsuleLeftKey() -> Bool {
    guard capsuleExpanded, let inputController, let menu = inputController.rimeMenuInfo() else { return false }
    let global = menu.pageNo * menu.pageSize + menu.highlighted
    guard global > 0 else { return true }
    _ = inputController.highlightFullCandidate(global - 1)
    return true
  }

  @discardableResult
  func capsuleRightKey() -> Bool {
    guard capsuleExpanded, let inputController, let menu = inputController.rimeMenuInfo() else { return false }
    let global = menu.pageNo * menu.pageSize + menu.highlighted
    _ = inputController.highlightFullCandidate(global + 1)
    return true
  }

  /// Escape while expanded: collapse the grid without clearing the input.
  @discardableResult
  func capsuleEscapeKey() -> Bool {
    guard capsuleExpanded else { return false }
    capsuleExpanded = false
    // Keep the grid window state — the unified collapsed row renders from the
    // same windowed fetch (see capsuleUpKey).
    // Keep the highlight where the grid left it.
    if let inputController, let menu = inputController.rimeMenuInfo() {
      self.index = min(max(menu.highlighted, 0), max(0, candidates.count - 1))
    }
    update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
           highlighted: self.index, page: page, lastPage: lastPage, update: false)
    return true
  }

  // swiftlint:disable:next cyclomatic_complexity function_parameter_count
  func update(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted index: Int, page: Int, lastPage: Bool, update: Bool) {
    if update {
      self.preedit = preedit
      self.selRange = selRange
      self.caretPos = caretPos
      self.candidates = candidates
      self.comments = comments
      self.labels = labels
      self.index = index
      self.page = page
      self.lastPage = lastPage
    }
    cursorIndex = index

    if !candidates.isEmpty || !preedit.isEmpty {
      statusMessage = ""
      statusTimer?.invalidate()
      statusTimer = nil
    } else {
      if !statusMessage.isEmpty {
        show(status: statusMessage)
        statusMessage = ""
      } else if statusTimer == nil {
        hide()
      }
      return
    }

    // Capture the transition when the expanded state flips. Expanding needs
    // no snapshot: the window simply grows and reveals the grid below, whose
    // top row is pixel-identical to the collapsed row. Collapsing keeps the
    // grid rendered while the window shrinks (rows clip away at the bottom),
    // so stash the current render state to restore during the morph.
    if capsuleExpanded != lastRenderedExpanded {
      let canMorph = isVisible && !lastPanelFrame.isEmpty && contentView != nil
        && contentView!.boundsRotation == 0 && !contentView!.bounds.isEmpty
      if capsuleExpanded {
        pendingCollapseState = nil
        pendingMorphKind = canMorph ? .expand : nil
      } else {
        pendingCollapseState = canMorph ? captureCollapseState() : nil
        pendingMorphKind = pendingCollapseState != nil ? .collapse : nil
      }
    }

    let theme = view.currentTheme
    currentScreen()

    let text = NSMutableAttributedString()
    let preeditRange: NSRange
    let highlightedPreeditRange: NSRange

    if !preedit.isEmpty {
      preeditRange = NSRange(location: 0, length: preedit.utf16.count)
      highlightedPreeditRange = selRange

      let line = NSMutableAttributedString(string: preedit)
      line.addAttributes(theme.preeditAttrs, range: preeditRange)
      line.addAttributes(theme.preeditHighlightedAttrs, range: selRange)
      text.append(line)

      text.addAttribute(.paragraphStyle, value: theme.preeditParagraphStyle, range: NSRange(location: 0, length: text.length))
      if !candidates.isEmpty {
        text.append(NSAttributedString(string: "\n", attributes: theme.preeditAttrs))
      }
    } else {
      preeditRange = .empty
      highlightedPreeditRange = .empty
    }

    // Build one attributed line per candidate first, so capsule mode can window
    // them into a single scrollable row before assembling the final text.
    struct CandidateLine {
      let line: NSMutableAttributedString
      let labeledLine: NSAttributedString
      let width: CGFloat
    }
    var lines = [CandidateLine]()
    // Collapsed capsule row and expanded grid share ONE layout engine: the
    // collapsed row IS the grid's current-page row (same windowed fetch, same
    // per-column widths, same kerned separators), so the expand/collapse morph
    // handoff is pixel-identical — the pill and cells never jump.
    let capsuleRow = theme.capsuleMode && theme.linear && !theme.vertical && !capsuleExpanded && preedit.isEmpty
    // Both states render the windowed candidate list from Rime; only the
    // highlighted row carries digit labels.
    let useGrid = capsuleExpanded || capsuleRow
    var gridList: [(text: String, comment: String)] = []
    var gridLabelRow = -1
    var renderIndex = index
    if useGrid, let inputController, let menu = inputController.rimeMenuInfo() {
      // Columns = Rime's page size: one page per grid row (Ifboard-style).
      // The highlight is derived live from the menu, never cached.
      let columns = menu.pageSize
      gridColumns = columns
      if menu.pageNo < gridRowWindowStart { gridRowWindowStart = menu.pageNo }
      if menu.pageNo >= gridRowWindowStart + gridRowsPerScreen { gridRowWindowStart = menu.pageNo - gridRowsPerScreen + 1 }
      gridRowWindowStart = max(0, gridRowWindowStart)
      gridList = inputController.fullCandidateList(from: gridRowWindowStart * columns, limit: gridRowsPerScreen * columns)
      renderIndex = (menu.pageNo - gridRowWindowStart) * columns + menu.highlighted
      gridLabelRow = menu.pageNo - gridRowWindowStart
    }
    if useGrid, gridList.isEmpty {
      gridList = candidates.map { (text: $0, comment: "") }
      renderIndex = index
      gridLabelRow = 0
    }
    let renderCount = useGrid ? gridList.count : candidates.count
    for i in 0..<renderCount {
      let attrs = i == renderIndex ? theme.highlightedAttrs : theme.attrs
      let labelAttrs = i == renderIndex ? theme.labelHighlightedAttrs : theme.labelAttrs
      var commentAttrs = i == renderIndex ? theme.commentHighlightedAttrs : theme.commentAttrs

      let label: String
      if useGrid {
        // Ifboard: only the highlighted row (== Rime's current page) carries
        // digit labels, because digit keys select exactly that row.
        let columns = max(gridColumns, 1)
        if i / columns == gridLabelRow {
          let column = i % columns
          if labels.count > 1 && column < labels.count {
            label = labels[column]
          } else if labels.count == 1 && column < labels.first!.count {
            label = String(labels.first![labels.first!.index(labels.first!.startIndex, offsetBy: column)])
          } else {
            label = "\(column + 1)"
          }
        } else {
          label = ""
        }
      } else if theme.candidateFormat.contains(/\[label\]/) {
        if labels.count > 1 && i < labels.count {
          label = labels[i]
        } else if labels.count == 1 && i < labels.first!.count {
          label = String(labels.first![labels.first!.index(labels.first!.startIndex, offsetBy: i)])
        } else {
          label = "\(i+1)"
        }
      } else {
        label = ""
      }

      let candidate = (useGrid ? gridList[i].text : candidates[i]).precomposedStringWithCanonicalMapping
      let comment = (useGrid ? gridList[i].comment : comments[i]).precomposedStringWithCanonicalMapping

      let line = NSMutableAttributedString(string: theme.candidateFormat, attributes: labelAttrs)
      let candidateText = NSMutableAttributedString(string: candidate, attributes: attrs)
      if useGrid || candidate.count <= 5 {
        preventLineBreaks(in: candidateText)
      }
      // Apply semantic accent/warning colors only for non-highlighted rows
      if let inputController, !inputController.specialCommentIndices.isEmpty && i != renderIndex {
        if let accent = inputController.specialCommentIndices[.commentHighlight], accent.contains(i) {
          commentAttrs[.foregroundColor] = theme.accentCommentTextColor
        } else if let warning = inputController.specialCommentIndices[.commentWarning], warning.contains(i) {
          commentAttrs[.foregroundColor] = theme.warningCommentTextColor
        }
      }
      let labelText: NSAttributedString
      if useGrid && label.isEmpty {
        // Unlabeled cells still reserve the label width with a transparent
        // digit, so text columns align across rows (Ifboard reserves
        // label_width in every cell).
        var clearAttrs = theme.labelAttrs
        clearAttrs[.foregroundColor] = NSColor.clear
        labelText = NSAttributedString(string: "0", attributes: clearAttrs)
      } else if useGrid {
        // Pad the digit with kern so its advance exactly equals the "0"
        // placeholder width — digits like "1" are narrower and would leave
        // the labeled row's text a couple of points out of alignment.
        let placeholderWidth = NSAttributedString(string: "0", attributes: theme.labelAttrs)
          .boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
        let digitWidth = NSAttributedString(string: label, attributes: labelAttrs)
          .boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
        var attrs = labelAttrs
        attrs[.kern] = placeholderWidth - digitWidth
        labelText = NSAttributedString(string: label, attributes: attrs)
      } else {
        labelText = NSAttributedString(string: label, attributes: labelAttrs)
      }
      let commentText = NSAttributedString(string: comment, attributes: commentAttrs)
      replace(placeholder: "[label]", in: line, with: labelText)
      let labeledLine = line.copy() as! NSAttributedString
      replace(placeholder: "[candidate]", in: line, with: candidateText)
      replace(placeholder: "[comment]", in: line, with: commentText)

      if useGrid || line.length <= 10 {
        preventLineBreaks(in: line)
      }

      let rawWidth = line.boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
      let width = rawWidth.isFinite && rawWidth > 0 ? rawWidth : 40 as CGFloat
      lines.append(CandidateLine(line: line, labeledLine: labeledLine, width: width))
    }

    // Collapsed: single capsule row (unified with the grid layout below).
    // Expanded: official-style grid with columns aligned across rows.
    var candidateRanges = [NSRange]()
    // Collapsed capsule scroller: offset of the highlighted candidate within
    // the visible sliding window (0 when everything fits or when expanded).
    var collapsedHighlightOffset = 0
    if capsuleExpanded {
      let gap: CGFloat = max(8, (theme.candidateSpacing ?? 4) + 2 * theme.hilitePaddingX)
      let baseSpaceWidth = NSAttributedString(string: " ", attributes: theme.attrs)
        .boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
      // Columns = Rime page size (one page per grid row, Ifboard-style);
      // the 5-row window and its sliding are handled in the grid fetch above.
      let columns = max(gridColumns, 1)
      // Rows flow at their own natural widths with a uniform gap — each cell's
      // slot is its own text width. (Sizing columns by the widest cell over 5
      // pages made single-char rows pick up huge gaps from long phrases on
      // other pages, and blew short rows out to 450pt+.) Natural flow also
      // makes the grid's first row identical to the collapsed capsule row, so
      // the expand/collapse handoff has nothing to jump.
      var rowStart = 0
      let rowLimit = lines.count
      while rowStart < rowLimit {
        let rowEnd = min(rowStart + columns, lines.count)
        let rowRangeStart = text.length
        for c in rowStart..<rowEnd {
          if c > rowStart {
            var sepAttrs = theme.attrs
            sepAttrs[.kern] = max(0, gap - baseSpaceWidth)
            text.append(NSAttributedString(string: " ", attributes: sepAttrs))
          }
          candidateRanges.append(NSRange(location: text.length, length: lines[c].line.length))
          text.append(lines[c].line)
        }
        let rowStyle = theme.paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
        rowStyle.paragraphSpacing = 4
        rowStyle.paragraphSpacingBefore = rowStart == 0 ? 0 : 4
        text.addAttribute(.paragraphStyle, value: rowStyle, range: NSRange(location: rowRangeStart, length: text.length - rowRangeStart))
        if rowEnd < lines.count {
          text.append(NSAttributedString(string: "\n", attributes: theme.attrs))
        }
        rowStart = rowEnd
      }
    } else if capsuleRow {
      // Collapsed single row: render the current page's row from the same
      // windowed lines the grid uses, in the SAME natural flow with the same
      // uniform gap — pixel-identical to the grid's first row when on the
      // window's first page, so the expand/collapse morph never moves a cell.
      let gap: CGFloat = max(8, (theme.candidateSpacing ?? 4) + 2 * theme.hilitePaddingX)
      let baseSpaceWidth = NSAttributedString(string: " ", attributes: theme.attrs)
        .boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
      let columns = max(gridColumns, 1)
      // The current page's row inside the fetched window.
      let sliceStart = min(max(gridLabelRow, 0) * columns, max(0, lines.count - 1))
      let sliceEnd = min(sliceStart + columns, lines.count)
      // Sliding window: keep as many whole candidates as the row width allows,
      // always containing the highlighted cell.
      let avail = max(60, maxTextWidth() - 4)
      let hiInSlice = min(max(renderIndex - sliceStart, 0), max(0, sliceEnd - sliceStart - 1))
      var windowStart = sliceStart
      var windowEnd = sliceStart
      var w: CGFloat = 0
      var n = 0
      while n < sliceEnd - sliceStart {
        let add = lines[sliceStart + n].width + (n > 0 ? gap : 0)
        if n > 0, w + add > avail { break }
        w += add
        n += 1
      }
      if hiInSlice < n {
        windowEnd = sliceStart + n
      } else {
        windowStart = sliceStart + hiInSlice
        w = lines[windowStart].width
        while windowStart > sliceStart {
          let add = gap + lines[windowStart - 1].width
          if w + add > avail { break }
          windowStart -= 1
          w += add
        }
        windowEnd = sliceStart + hiInSlice + 1
        while windowEnd < sliceEnd {
          let add = gap + lines[windowEnd].width
          if w + add > avail { break }
          w += add
          windowEnd += 1
        }
      }
      for i in windowStart..<windowEnd {
        if i > windowStart {
          // Same kerned separator the grid rows use.
          var sepAttrs = theme.attrs
          sepAttrs[.kern] = max(0, gap - baseSpaceWidth)
          let sep = NSAttributedString(string: " ", attributes: sepAttrs)
          text.append(sep)
          view.separatorWidth = sep.boundingRect(with: .zero).width
        }
        let paragraphStyleCandidate = (i == windowStart ? theme.firstParagraphStyle : theme.paragraphStyle).mutableCopy() as! NSMutableParagraphStyle
        paragraphStyleCandidate.paragraphSpacingBefore -= theme.linespace
        paragraphStyleCandidate.lineSpacing = theme.linespace
        let line = lines[i].line
        line.addAttribute(.paragraphStyle, value: paragraphStyleCandidate, range: NSRange(location: 0, length: line.length))
        candidateRanges.append(NSRange(location: text.length, length: line.length))
        text.append(line)
      }
      collapsedHighlightOffset = renderIndex - windowStart
    } else {
      // Non-capsule themes: plain flowing layout (v1 behavior).
      let windowStart = 0
      let windowEnd = lines.count
      for i in windowStart..<windowEnd {
        let lineSeparator: NSAttributedString
        if linear, let spacing = theme.candidateSpacing {
          // Linear mode: exact separator advance = capsule gap + 2*hilite_padding_x,
          // using .kern on a space so font metrics and line height are untouched.
          let targetAdvance = max(0, spacing + 2 * theme.hilitePaddingX)
          let baseWidth = NSAttributedString(string: " ", attributes: theme.attrs).boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
          var sepAttrs = theme.attrs
          sepAttrs[.kern] = targetAdvance - baseWidth
          lineSeparator = NSAttributedString(string: " ", attributes: sepAttrs)
        } else {
          lineSeparator = NSAttributedString(string: linear ? "  " : "\n", attributes: theme.attrs)
        }
        if i > windowStart {
          text.append(lineSeparator)
        }
        let str = lineSeparator.mutableCopy() as! NSMutableAttributedString
        if vertical {
          str.addAttribute(.verticalGlyphForm, value: 1, range: NSRange(location: 0, length: str.length))
        }
        view.separatorWidth = str.boundingRect(with: .zero).width

        let paragraphStyleCandidate = (i == windowStart ? theme.firstParagraphStyle : theme.paragraphStyle).mutableCopy() as! NSMutableParagraphStyle
        if linear {
          paragraphStyleCandidate.paragraphSpacingBefore -= theme.linespace
          paragraphStyleCandidate.lineSpacing = theme.linespace
        }
        if !linear, let labelEnd = lines[i].labeledLine.string.firstMatch(of: /\[(candidate|comment)\]/)?.range.lowerBound {
          let labelString = lines[i].labeledLine.attributedSubstring(from: NSRange(location: 0, length: labelEnd.utf16Offset(in: lines[i].labeledLine.string)))
          let labelWidth = labelString.boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
          paragraphStyleCandidate.headIndent = labelWidth
        }
        let line = lines[i].line
        line.addAttribute(.paragraphStyle, value: paragraphStyleCandidate, range: NSRange(location: 0, length: line.length))

        candidateRanges.append(NSRange(location: text.length, length: line.length))
        text.append(line)
      }
    }

    view.textView.textContentStorage?.attributedString = text
    view.textView.setLayoutOrientation(vertical ? .vertical : .horizontal)

    // Force TextKit 2 layout before measuring wrapped text and highlight bounds.
    // The expanded grid must never wrap mid-row, so give it nearly the full
    // screen width instead of the normal single-row limit.
    let textWidth = capsuleExpanded ? gridTextWidth() : maxTextWidth()
    let maxTextHeight = vertical ? screenRect.width - theme.edgeInset.width * 2 : screenRect.height - theme.edgeInset.height * 2
    view.textContainer.size = NSSize(width: textWidth, height: maxTextHeight)
    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

    // Keep very tall wrapped text from auto-scrolling past the first line.
    view.textView.scrollToBeginningOfDocument(nil)

    view.capsuleDraw = capsuleRow
    // drawView indexes candidateRanges, which only contains the visible
    // window's cells — so the pill index must be window-relative. Expanded:
    // renderIndex is already window-relative. Collapsed: index - windowStart
    // == collapsedHighlightOffset. (Passing renderIndex - offset used to
    // collapse to windowStart (0), pinning the pill to the first cell no
    // matter where the highlight actually was.)
    let pillIndex = capsuleRow ? collapsedHighlightOffset : renderIndex
    view.drawView(candidateRanges: candidateRanges, hilightedIndex: pillIndex, preeditRange: preeditRange, highlightedPreeditRange: highlightedPreeditRange, canPageUp: page > 0, canPageDown: !lastPage)
    show()
  }

  func updateStatus(long longMessage: String, short shortMessage: String) {
    let theme = view.currentTheme
    switch theme.statusMessageType {
    case .mix:
      statusMessage = shortMessage.isEmpty ? longMessage : shortMessage
    case .long:
      statusMessage = longMessage
    case .short:
      if !shortMessage.isEmpty {
        statusMessage = shortMessage
      } else if let initial = longMessage.first {
        statusMessage = String(initial)
      } else {
        statusMessage = ""
      }
    }
  }

  func load(config: SquirrelConfig, forDarkMode isDark: Bool) {
    if isDark {
      view.darkTheme = SquirrelTheme()
      view.darkTheme.load(config: config, dark: true)
    } else {
      view.lightTheme = SquirrelTheme()
      view.lightTheme.load(config: config, dark: isDark)
    }
  }
}

private extension SquirrelPanel {
  /// Captures the current rendered state (grid) so it can be put back on
  /// screen while the window shrinks during a collapse morph.
  private func captureCollapseState() -> CollapsePreviewState? {
    guard let contentView, let attributed = view.textContentStorage.attributedString?.copy() as? NSAttributedString else { return nil }
    return CollapsePreviewState(
      attributed: attributed,
      candidateRanges: view.candidateRanges,
      hilightedIndex: view.hilightedIndex,
      preeditRange: view.preeditRange,
      highlightedPreeditRange: view.highlightedPreeditRange,
      canPageUp: view.canPageUp,
      canPageDown: view.canPageDown,
      capsuleDraw: view.capsuleDraw,
      separatorWidth: view.separatorWidth,
      naturalSize: contentView.bounds.size,
      viewFrame: view.frame,
      textViewFrame: view.textView.frame,
      backFrame: back.frame,
      containerSize: view.textContainer.size,
      textInset: view.textView.textContainerInset)
  }

  /// Puts a captured render state back into the view hierarchy (used to keep
  /// the grid on screen while the window shrinks away the rows below).
  private func applyCollapseState(_ state: CollapsePreviewState) {
    guard let contentView else { return }
    view.textView.textContainerInset = state.textInset
    view.textContainer.widthTracksTextView = false
    view.textContainer.heightTracksTextView = false
    view.textContainer.size = state.containerSize
    view.textView.setLayoutOrientation(.horizontal)
    view.textContentStorage.attributedString = state.attributed
    contentView.frame = NSRect(origin: .zero, size: self.frame.size)
    contentView.bounds = NSRect(origin: .zero, size: state.naturalSize)
    view.frame = state.viewFrame
    view.textView.frame = state.textViewFrame
    view.textView.boundsRotation = 0
    view.textView.setBoundsOrigin(.zero)
    back.frame = state.backFrame
    back.isHidden = !view.currentTheme.translucency
    view.separatorWidth = state.separatorWidth
    view.capsuleDraw = state.capsuleDraw
    view.drawView(candidateRanges: state.candidateRanges, hilightedIndex: state.hilightedIndex, preeditRange: state.preeditRange, highlightedPreeditRange: state.highlightedPreeditRange, canPageUp: state.canPageUp, canPageDown: state.canPageDown)
    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
    view.needsDisplay = true
  }

  /// Re-renders the collapsed row once a collapse morph has finished (the
  /// morph itself kept showing the grid while the window shrank).
  func renderCollapsedFinal() {
    update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
           highlighted: index, page: page, lastPage: lastPage, update: false)
  }

  /// Stops a running morph, if any.
  private func cancelMorph() {
    if #available(macOS 14.0, *) {
      (transitionDisplayLink as? CADisplayLink)?.invalidate()
    }
    transitionDisplayLink = nil
    pendingCollapseState = nil
    if view.visibleFrameOverride != nil {
      view.visibleFrameOverride = nil
      view.needsDisplay = true
    }
  }

  /// Rounds a panel rect to whole points with the top edge pinned (and all
  /// other edges rounded consistently). AppKit snaps window frames to integer
  /// points anyway (flooring the origin and ceiling the size); doing the same
  /// rounding ourselves — and deriving the morph frames from these snapped
  /// endpoints — guarantees the window's real frame equals the frame the
  /// content is pinned to, so nothing wobbles by a point between frames.
  private func settledFrame(_ rect: NSRect) -> NSRect {
    let top = rect.maxY.rounded()
    let height = max(1, rect.height.rounded())
    let left = rect.minX.rounded()
    let width = max(1, rect.width.rounded())
    return NSRect(x: left, y: top - height, width: width, height: height)
  }

  /// Drives the expand/collapse as one continuous motion of the window frame
  /// itself — no snapshot overlay, no second window. The content stays laid
  /// out at its natural size, pinned to the panel's fixed top edge:
  ///   expand  — the grid sits underneath; growing the window reveals the rows
  ///             below the first row (which equals the collapsed row).
  ///   collapse— the grid stays on screen; shrinking the window clips the rows
  ///             away from the bottom until only the first row is left.
  private func startWindowMorph(target: NSRect, kind: MorphKind) {
    cancelMorph()
    let startFrame = self.frame
    transitionKind = kind
    guard let contentView, #available(macOS 14.0, *) else {
      setFrame(target, display: true)
      if kind == .collapse { renderCollapsedFinal() }
      return
    }

    transitionStartFrame = startFrame
    transitionTargetFrame = target
    transitionStartDate = Date()
    // Apply the start state immediately so the very first presented frame is
    // already the pinned/clipped layout (no one-frame flash of the full grid).
    applyMorphFrame(startFrame)

    let link = contentView.displayLink(target: self, selector: #selector(windowMorphStep(_:)))
    link.add(to: .main, forMode: .common)
    transitionDisplayLink = link
  }

  /// Sets one morph frame: the window frame is already snapped to whole points
  /// with a pinned top edge, the content view is pinned to that same top edge
  /// and the background is clamped to the same visible rect so the bottom
  /// corners stay rounded the whole way through.
  private func applyMorphFrame(_ f: NSRect) {
    guard let contentView else { return }
    setFrame(f, display: false)
    contentView.frame = NSRect(origin: .zero, size: f.size)
    contentView.bounds = NSRect(origin: NSPoint(x: 0, y: transitionNaturalHeight - f.height), size: f.size)
    view.visibleFrameOverride = NSRect(origin: .zero, size: f.size)
    view.needsDisplay = true
    contentView.displayIfNeeded()
    invalidateShadow()
  }

  @objc private func windowMorphStep(_ link: Any) {
    func stopLink() {
      if #available(macOS 14.0, *) {
        (link as? CADisplayLink)?.invalidate()
      }
    }
    guard contentView != nil else {
      stopLink()
      return
    }
    let duration = 0.26
    let t = min(1, max(0, -transitionStartDate.timeIntervalSinceNow / duration))
    let e = 1 - pow(1 - t, 3)  // easeOutCubic
    let s = transitionStartFrame
    let d = transitionTargetFrame
    // IMPORTANT: snap to whole points here. AppKit rounds window frames to
    // integer points on its own (floor origin, ceil size), so feeding it a
    // fractional frame makes the *actual* window top/edges drift by up to 1pt
    // per frame relative to the content we pinned with the fractional height —
    // that was the visible vertical jitter. Rounding ourselves, with the top
    // edge explicitly pinned, keeps window top == content top in every frame.
    let top = (s.maxY + (d.maxY - s.maxY) * e).rounded()
    let height = max(1, (s.height + (d.height - s.height) * e).rounded())
    let x = (s.minX + (d.minX - s.minX) * e).rounded()
    let width = max(1, (s.width + (d.width - s.width) * e).rounded())
    let f = NSRect(x: x, y: top - height, width: width, height: height)
    // display:false — the pinning/clamping below must be in place BEFORE this
    // frame renders.
    applyMorphFrame(f)
    if t >= 1 {
      stopLink()
      transitionDisplayLink = nil
      invalidateShadow()
      if transitionKind == .collapse {
        renderCollapsedFinal()
      } else {
        view.visibleFrameOverride = nil
        view.needsDisplay = true
        contentView?.displayIfNeeded()
      }
    }
  }

  func mousePosition() -> NSPoint {
    var point = NSEvent.mouseLocation
    point = self.convertPoint(fromScreen: point)
    return view.convert(point, from: nil)
  }

  func currentScreen() {
    if let screen = NSScreen.main {
      screenRect = screen.frame
    }
    for screen in NSScreen.screens where screen.frame.contains(position.origin) {
      screenRect = screen.frame
      break
    }
  }

  func maxTextWidth() -> CGFloat {
    let theme = view.currentTheme
    let font: NSFont = theme.font
    let fontScale = font.pointSize / 12
    let textWidthRatio = min(1, 1 / (vertical ? 4 : 3) + fontScale / 12)
    let maxWidth = if vertical {
      screenRect.height * textWidthRatio - theme.edgeInset.height * 2
    } else {
      screenRect.width * textWidthRatio - theme.edgeInset.width * 2
    }
    return maxWidth
  }

  /// Container width for the expanded grid: wide enough that a full page of
  /// long candidates never wraps mid-row.
  func gridTextWidth() -> CGFloat {
    let theme = view.currentTheme
    if vertical { return maxTextWidth() }
    return screenRect.width - theme.edgeInset.width * 2 - 20
  }

  // swiftlint:disable:next cyclomatic_complexity
  func show() {
    currentScreen()
    let theme = view.currentTheme
    if theme.native || view.darkTheme.available {
      self.appearance = NSApp.effectiveAppearance
    } else {
      // user configured only a light theme, set window appearance to light.
      self.appearance = NSAppearance(named: .aqua)
    }

    view.textView.textContainerInset = theme.edgeInset

    // Measure with the same width limit as update(): the expanded grid gets a
    // nearly full-screen container so rows never wrap.
    var textWidth = capsuleExpanded ? gridTextWidth() : maxTextWidth()
    // Measure natural text height before constraining the panel.
    view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)

    // Do not let NSTextView shrink the container to the current view width; it can loop or hide text.
    view.textContainer.widthTracksTextView = false
    view.textContainer.heightTracksTextView = false

    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
    view.textView.bounds.origin = .zero

    var contentRect = view.contentRect

    // Compute the largest size possible for a giant panel
    var naturalPanelSize = NSSize.zero
    if vertical {
      naturalPanelSize.width = contentRect.height + theme.edgeInset.height * 2
      naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
    } else {
      naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
      naturalPanelSize.height = contentRect.height + theme.edgeInset.height * 2
    }

    let maxAllowedWidth = screenRect.width * 0.95
    let maxAllowedHeight = screenRect.height * 0.95

    let requiresFullScreen = naturalPanelSize.width > maxAllowedWidth || naturalPanelSize.height > maxAllowedHeight

    if requiresFullScreen {
      // Expand line length before fullscreen scaling to avoid wasting screen space on narrow text.
      let area = contentRect.width * contentRect.height
      let screenRatio = maxAllowedWidth / maxAllowedHeight

      let optimalTextWidth: CGFloat
      if vertical {
        // Width = screen height in vertical mode
        optimalTextWidth = sqrt(area / screenRatio)
      } else {
        optimalTextWidth = sqrt(area * screenRatio)
      }

      // If there's extra room for text, tighten the layout
      if optimalTextWidth > textWidth {
        textWidth = optimalTextWidth
        view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

        contentRect = view.contentRect

        if vertical {
          naturalPanelSize.width = contentRect.height + theme.edgeInset.height * 2
          naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
        } else {
          naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          naturalPanelSize.height = contentRect.height + theme.edgeInset.height * 2
        }
      }
    }

    var panelRect = NSRect.zero

    if requiresFullScreen {
      let scaleX = maxAllowedWidth / naturalPanelSize.width
      let scaleY = maxAllowedHeight / naturalPanelSize.height
      let scale = min(scaleX, scaleY)

      panelRect.size = NSSize(width: naturalPanelSize.width * scale, height: naturalPanelSize.height * scale)

      panelRect.origin = NSPoint(
        x: screenRect.minX + (screenRect.width - panelRect.width) / 2,
        y: screenRect.minY + (screenRect.height - panelRect.height) / 2
      )

      maxHeight = 0
    } else {
      if theme.memorizeSize && (vertical && position.midY / screenRect.height < 0.5) ||
          (vertical && position.minX + max(contentRect.width, maxHeight) + theme.edgeInset.width * 2 > screenRect.maxX) {
        if contentRect.width >= maxHeight {
          maxHeight = contentRect.width
        } else {
          contentRect.size.width = maxHeight
          if vertical {
            naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          } else {
            naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          }
        }
      }

      panelRect.size = naturalPanelSize

      if vertical {
        // Anchor vertical panels on one side of the cursor to avoid jumping while typing.
        if position.midY / screenRect.height >= 0.5 {
          panelRect.origin.y = position.minY - SquirrelTheme.offsetHeight - panelRect.height + theme.pagingOffset
        } else {
          panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight
        }
        panelRect.origin.x = position.minX - panelRect.width - SquirrelTheme.offsetHeight
        if view.preeditRange.length > 0, let preeditTextRange = view.convert(range: view.preeditRange) {
          let preeditRect = view.contentRect(range: preeditTextRange)
          panelRect.origin.x += preeditRect.height + theme.edgeInset.width
        }
      } else {
        panelRect.origin = NSPoint(x: position.minX - theme.pagingOffset, y: position.minY - SquirrelTheme.offsetHeight - panelRect.height)
      }

      if panelRect.maxX > screenRect.maxX { panelRect.origin.x = screenRect.maxX - panelRect.width }
      if panelRect.minX < screenRect.minX { panelRect.origin.x = screenRect.minX }
      if panelRect.minY < screenRect.minY {
        if vertical { panelRect.origin.y = screenRect.minY } else { panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight }
      }
      if panelRect.maxY > screenRect.maxY { panelRect.origin.y = screenRect.maxY - panelRect.height }
      if panelRect.minY < screenRect.minY { panelRect.origin.y = screenRect.minY }
    }

    let morphKind = pendingMorphKind
    pendingMorphKind = nil
    let morphing = morphKind != nil
    let targetFrame = settledFrame(panelRect)
    if !morphing {
      // Cancel any still-running morph before jumping straight to the layout.
      cancelMorph()
      self.setFrame(targetFrame, display: true)
    }

    // Keep the window frame at the scaled physical size while drawing in natural coordinates through bounds.
    contentView!.frame = NSRect(origin: .zero, size: panelRect.size)
    contentView!.bounds = NSRect(origin: .zero, size: naturalPanelSize)

    if vertical {
      contentView!.boundsRotation = -90
      contentView!.setBoundsOrigin(NSPoint(x: 0, y: naturalPanelSize.width))
    } else {
      contentView!.boundsRotation = 0
      contentView!.setBoundsOrigin(.zero)
    }

    view.textView.boundsRotation = 0
    view.textView.setBoundsOrigin(.zero)

    // Subviews must read the post-rotation bounds; Cocoa adjusts the origin and swaps dimensions in vertical mode.
    let subviewFrame = contentView!.bounds
    view.frame = subviewFrame

    var textFrame = subviewFrame
    textFrame.size.width -= theme.pagingOffset
    textFrame.origin.x += theme.pagingOffset
    view.textView.frame = textFrame

    if theme.translucency {
      var backFrame = subviewFrame
      backFrame.size.width += theme.pagingOffset
      back.frame = backFrame
      back.appearance = NSApp.effectiveAppearance
      back.isHidden = false
    } else {
      back.isHidden = true
    }

    // One-shot morph: the window frame itself interpolates from the old frame
    // to the new one while the content stays pinned at the top — growing
    // reveals the grid downward, shrinking clips rows away from the bottom.
    if let kind = morphKind {
      if kind == .collapse, let old = pendingCollapseState {
        // Put the grid back on screen for the shrink; the collapsed row is
        // rendered once the window has reached the collapsed height.
        applyCollapseState(old)
        transitionNaturalHeight = old.naturalSize.height
      } else {
        transitionNaturalHeight = naturalPanelSize.height
      }
      startWindowMorph(target: targetFrame, kind: kind)
    }
    lastPanelFrame = self.frame
    lastRenderedExpanded = capsuleExpanded

    alphaValue = theme.alpha
    invalidateShadow()
    orderFront(nil)
    // voila!
  }

  func show(status message: String) {
    let theme = view.currentTheme
    let text = NSMutableAttributedString(string: message, attributes: theme.attrs)
    text.addAttribute(.paragraphStyle, value: theme.paragraphStyle, range: NSRange(location: 0, length: text.length))
    view.textContentStorage.attributedString = text
    view.textView.setLayoutOrientation(vertical ? .vertical : .horizontal)
    view.capsuleDraw = theme.capsuleMode
    view.drawView(candidateRanges: [NSRange(location: 0, length: text.length)], hilightedIndex: -1,
                  preeditRange: .empty, highlightedPreeditRange: .empty, canPageUp: false, canPageDown: false)
    show()

    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: SquirrelTheme.showStatusDuration, repeats: false) { _ in
      self.hide()
    }
  }

  func replace(placeholder: String, in text: NSMutableAttributedString, with replacement: NSAttributedString) {
    let string = text.string
    for range in string.ranges(of: placeholder).reversed() {
      text.replaceCharacters(in: convert(range: range, in: string), with: replacement)
    }
  }

  func preventLineBreaks(in text: NSMutableAttributedString) {
    let string = text.string
    let range = convert(range: string.dropFirst().startIndex..<string.endIndex, in: string)
    text.addAttribute(.noBreak, value: true, range: range)
  }

  func convert(range: Range<String.Index>, in string: String) -> NSRange {
    let startPos = range.lowerBound.utf16Offset(in: string)
    let endPos = range.upperBound.utf16Offset(in: string)
    return NSRange(location: startPos, length: endPos - startPos)
  }

  static func makeBackgroundView() -> NSView {
    if #available(macOS 26.0, *) {
      let glassView = NSGlassEffectView()
      glassView.style = .regular
      return glassView
    } else {
      let visualEffectView = NSVisualEffectView()
      visualEffectView.blendingMode = .behindWindow
      visualEffectView.material = .hudWindow
      visualEffectView.state = .active
      return visualEffectView
    }
  }
}

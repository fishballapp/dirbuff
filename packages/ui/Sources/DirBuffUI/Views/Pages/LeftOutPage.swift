import DirBuffCore
import SwiftUI

/// What's Left Out…, pushed from Backup's card: what the user left out, with **Leave Out** to add
/// to it and **Bring Back** on each, then what DirBuff leaves out, in groups that collapse, and
/// what it leaves out by rule alone.
public struct LeftOutPage: View {
  /// Nil once the folder no longer wears Backup.
  public var state: LeftOutPageState?
  public var folderName: String
  public var folderPath: String
  public var onChooseFilesToLeaveOut: () -> Void
  public var onLeaveOutByName: () -> Void
  public var onBringBack: (LeaveOut) -> Void
  /// Shows these in Finder: one item, or the folder.
  public var onShowInFinder: ([URL]) -> Void
  public var onBrowseBackup: () -> Void

  @State private var isShowingAllUserLeftOut = false
  /// The groups the user opened or closed, away from how each starts.
  @State private var toggledGroups: Set<LeftOutGroup.Kind> = []
  @State private var groupsShowingAll: Set<LeftOutGroup.Kind> = []

  public init(
    state: LeftOutPageState?,
    folderName: String,
    folderPath: String,
    onChooseFilesToLeaveOut: @escaping () -> Void = {},
    onLeaveOutByName: @escaping () -> Void = {},
    onBringBack: @escaping (LeaveOut) -> Void = { _ in },
    onShowInFinder: @escaping ([URL]) -> Void = { _ in },
    onBrowseBackup: @escaping () -> Void = {},
    toggledGroups: Set<LeftOutGroup.Kind> = [],
    groupsShowingAll: Set<LeftOutGroup.Kind> = []
  ) {
    self.state = state
    self.folderName = folderName
    self.folderPath = folderPath
    self.onChooseFilesToLeaveOut = onChooseFilesToLeaveOut
    self.onLeaveOutByName = onLeaveOutByName
    self.onBringBack = onBringBack
    self.onShowInFinder = onShowInFinder
    self.onBrowseBackup = onBrowseBackup
    self._toggledGroups = State(initialValue: toggledGroups)
    self._groupsShowingAll = State(initialValue: groupsShowingAll)
  }

  public var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Palette.paper)
      .navigationTitle(folderName)
      .navigationSubtitle("Backup · What's left out")
      .toolbar {
        FolderTitleIcon(path: folderPath)
        ToolbarItem(placement: .primaryAction) {
          GhostIconButton(
            "Browse Backup", systemImage: GhostIconButton.historySymbol, action: onBrowseBackup)
        }
        if state?.isFolderAvailable == true {
          ToolbarItem(placement: .primaryAction) {
            GhostIconButton("Show in Finder", systemImage: GhostIconButton.finderSymbol) {
              onShowInFinder([URL(fileURLWithPath: folderPath)])
            }
          }
        }
      }
  }

  @ViewBuilder
  private var content: some View {
    if let state {
      // Every sentence is inside the scroll view: one that wraps outside it, measured as the page
      // is pushed, grew the window's content past the window and drew it blank.
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          if let note = state.unavailableNote {
            Text(note)
              .font(.subheadline)
              .foregroundStyle(Palette.inkTertiary)
              .frame(maxWidth: 620, alignment: .leading)
              .padding(.leading, FilesColumns.leadingInset)
              .padding(.trailing, FilesColumns.trailingInset)
              .padding(.top, 14)
          }
          userSection(state)
          Text("Left out by DirBuff")
            .font(.headline)
            .foregroundStyle(Palette.ink)
            .accessibilityAddTraits(.isHeader)
            .padding(.leading, FilesColumns.leadingInset)
            .padding(.top, 24)
            .padding(.bottom, 10)
          ForEach(state.groups) { group in
            groupView(group, isFolderAvailable: state.isFolderAvailable)
          }
          footer(state.footer)
        }
        .padding(.bottom, 24)
      }
      .onChange(of: state.userLeftOut) { old, new in
        isShowingAllUserLeftOut = LeftOutPageState.isShowingAllUserLeftOut(
          after: old, new, wasShowingAll: isShowingAllUserLeftOut)
      }
    } else {
      FilesEmptyView(
        title: "\(folderName) isn't backed up",
        detail: "Backup was taken off, so nothing is left out.")
    }
  }

  // MARK: You left out

  @ViewBuilder
  private func userSection(_ state: LeftOutPageState) -> some View {
    HStack(spacing: 8) {
      Text("You left out")
        .font(.headline)
        .foregroundStyle(Palette.ink)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 8)
      leaveOutMenu(disabledReason: state.chooseFilesDisabledReason)
    }
    .padding(.leading, FilesColumns.leadingInset)
    .padding(.trailing, FilesColumns.trailingInset)
    .padding(.top, 16)
    .padding(.bottom, 8)
    Palette.rule.frame(height: 1)
    if state.userLeftOut.isEmpty {
      Text("Nothing yet.")
        .font(.callout)
        .foregroundStyle(Palette.inkTertiary)
        .padding(.leading, FilesColumns.leadingInset)
        .padding(.vertical, 8)
    } else {
      let fold = state.userFold(isShowingAll: isShowingAllUserLeftOut)
      ForEach(Array(visible(state.userLeftOut, fold).enumerated()), id: \.element.id) {
        index, entry in
        LeftOutRow(
          entry: entry, isStriped: index.isMultiple(of: 2),
          isFolderAvailable: state.isFolderAvailable, hasWhy: false,
          onBringBack: onBringBack, onShowInFinder: onShowInFinder)
      }
      foldControls(fold) { isShowingAllUserLeftOut.toggle() }
    }
  }

  private func leaveOutMenu(disabledReason: String?) -> some View {
    Menu("Leave Out") {
      Button(action: onChooseFilesToLeaveOut) {
        Text("Choose Files or Folders…")
        if let disabledReason {
          Text(disabledReason)
        }
      }
      .disabled(disabledReason != nil)
      Button("Leave Out by Name…", action: onLeaveOutByName)
    }
    .controlSize(.regular)
    .fixedSize()
    .help("Choose files, folders or names to leave out of future backups")
  }

  // MARK: Left out by DirBuff

  private func groupView(_ group: LeftOutGroup, isFolderAvailable: Bool) -> some View {
    let isCollapsed = group.isExpandedAtFirst == toggledGroups.contains(group.kind)
    let fold = group.fold(isShowingAll: groupsShowingAll.contains(group.kind))
    return VStack(alignment: .leading, spacing: 0) {
      LeftOutGroupHeader(
        group: group, isCollapsed: isCollapsed,
        onToggle: { toggledGroups.formSymmetricDifference([group.kind]) })
      if !isCollapsed {
        if let subline = group.subline {
          Text(subline)
            .font(.subheadline)
            .foregroundStyle(Palette.inkSecondary)
            .frame(maxWidth: 620, alignment: .leading)
            .padding(.leading, FilesColumns.leadingInset)
            .padding(.trailing, FilesColumns.trailingInset)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
        ForEach(Array(visible(group.entries, fold).enumerated()), id: \.element.id) {
          index, entry in
          LeftOutRow(
            entry: entry, isStriped: index.isMultiple(of: 2),
            isFolderAvailable: isFolderAvailable, hasWhy: group.hasWhy,
            onBringBack: onBringBack, onShowInFinder: onShowInFinder)
        }
        foldControls(fold) { groupsShowingAll.formSymmetricDifference([group.kind]) }
          .padding(.bottom, 6)
      }
    }
  }

  @ViewBuilder
  private func footer(_ footer: LeftOutFooter) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let heading = footer.heading {
        Text(heading)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Palette.inkTertiary)
          .accessibilityAddTraits(.isHeader)
          .padding(.bottom, 2)
      }
      ForEach(footer.lines, id: \.text) { line in
        Text(line.text)
          .font(line.isLead ? .callout : .subheadline)
          .foregroundStyle(line.isLead ? Palette.inkSecondary : Palette.inkTertiary)
      }
    }
    .frame(maxWidth: 620, alignment: .leading)
    .padding(.leading, FilesColumns.leadingInset)
    .padding(.trailing, FilesColumns.trailingInset)
    // With no group above, the lines follow the section heading directly.
    .padding(.top, footer.heading == nil ? 0 : 14)
  }

  // MARK: Folding

  private func visible(_ entries: [LeftOutEntry], _ fold: LeftOutFold) -> ArraySlice<LeftOutEntry> {
    if case .folded(let count, _) = fold { return entries.prefix(count) }
    return entries[...]
  }

  @ViewBuilder
  private func foldControls(_ fold: LeftOutFold, toggle: @escaping () -> Void) -> some View {
    switch fold {
    case .flat:
      EmptyView()
    case .folded(_, let title):
      foldButton(title, action: toggle)
    case .expanded(let note):
      if let note {
        Text(note)
          .font(.subheadline)
          .foregroundStyle(Palette.inkTertiary)
          .padding(.leading, FilesColumns.leadingInset)
          .padding(.trailing, FilesColumns.trailingInset)
          .padding(.top, 6)
      }
      foldButton("Show fewer", action: toggle)
    }
  }

  private func foldButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.callout)
        .foregroundStyle(Palette.inkTertiary)
        .padding(.leading, FilesColumns.leadingInset)
        .padding(.trailing, FilesColumns.trailingInset)
        .padding(.top, 5)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
  }
}

/// A group's Well band: a chevron, its title and its count, a click opening or closing it.
private struct LeftOutGroupHeader: View {
  var group: LeftOutGroup
  var isCollapsed: Bool
  var onToggle: () -> Void

  var body: some View {
    Button(action: onToggle) {
      HStack(spacing: 8) {
        Image(systemName: "chevron.down")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(Palette.quiet)
          .rotationEffect(isCollapsed ? .degrees(-90) : .zero)
          .frame(width: 14)
          .accessibilityHidden(true)
        Text(group.title).fontWeight(.semibold).foregroundStyle(Palette.ink)
        Text(group.countLabel).font(.callout).foregroundStyle(Palette.inkTertiary)
        Spacer()
      }
      .monospacedDigit()
      .padding(.leading, 10)
      .padding(.trailing, FilesColumns.trailingInset)
      .frame(height: 34)
      .background(Palette.well)
      .overlay(alignment: .top) { Palette.rule.frame(height: 1) }
      .overlay(alignment: .bottom) { Palette.rule.frame(height: 1) }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(group.title), \(group.countLabel)")
    .accessibilityHint(isCollapsed ? "Expands the group" : "Collapses the group")
  }
}

private enum LeftOutColumns {
  static let why: CGFloat = 220
}

/// One thing left out: its name over the folders it is in, why (Home's defaults), **Bring Back**
/// (what the user left out), and the Finder button, whose column stays while the folder is on this
/// Mac so the rows line up.
private struct LeftOutRow: View {
  var entry: LeftOutEntry
  var isStriped: Bool
  var isFolderAvailable: Bool
  var hasWhy: Bool
  var onBringBack: (LeaveOut) -> Void
  var onShowInFinder: ([URL]) -> Void

  var body: some View {
    HStack(spacing: FilesColumns.spacing) {
      RelativePathLabel(name: entry.title, parent: entry.parent)
        .help(entry.tooltip ?? "")
        .frame(maxWidth: .infinity, alignment: .leading)
      if hasWhy {
        Text(entry.why ?? "")
          .foregroundStyle(Palette.inkSecondary)
          .lineLimit(1)
          .frame(width: LeftOutColumns.why, alignment: .leading)
      }
      if let bringBack = entry.bringBack {
        Button("Bring Back") { onBringBack(bringBack) }
          .controlSize(.small)
          .help(entry.bringBackHelp ?? "")
      }
      if isFolderAvailable {
        Group {
          if let revealPath = entry.revealPath {
            GhostIconButton("Show in Finder", systemImage: GhostIconButton.finderSymbol) {
              onShowInFinder([URL(fileURLWithPath: revealPath)])
            }
          } else {
            Color.clear
          }
        }
        .frame(width: FilesColumns.actions, height: 22, alignment: .trailing)
      }
    }
    .font(.callout)
    .padding(.leading, FilesColumns.leadingInset)
    .padding(.trailing, FilesColumns.trailingInset)
    .padding(.vertical, 6)
    .background(isStriped ? Color.primary.opacity(0.022) : .clear)
    .accessibilityElement(children: .contain)
  }
}

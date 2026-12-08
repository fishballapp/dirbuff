import DirBuffCore
import SwiftUI

/// The foot of Backup's card: what the backup leaves out, in words, with **Leave Out** to add to it
/// and **Bring Back** on what the user left out, and the folder's latest backups, newest first.
struct BackupCardSections: View {
  /// What a long "You left out:" list shows before "and N more".
  nonisolated static let visibleUserLeftOutCount = 5

  var detail: BackupCardDetail
  var onChooseFilesToLeaveOut: () -> Void
  var onLeaveOutByName: () -> Void
  var onBringBack: (LeaveOut) -> Void

  @State private var isShowingAllLeftOut = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 0) {
          head("Left Out")
          Spacer(minLength: 8)
          leaveOutMenu
        }
        ForEach(detail.leftOut, id: \.self) { line in
          Text(line)
            .font(.subheadline)
            .foregroundStyle(Palette.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 620, alignment: .leading)
        }
        if !detail.userLeftOut.isEmpty {
          userLeftOut
            .frame(maxWidth: 620, alignment: .leading)
        }
      }
      .onChange(of: detail.userLeftOut) { old, new in
        isShowingAllLeftOut = Self.isShowingAllUserLeftOut(
          after: old, new, wasShowingAll: isShowingAllLeftOut)
      }

      VStack(alignment: .leading, spacing: 4) {
        head("Latest Backups")
        if detail.recent.isEmpty {
          Text("None yet.")
            .font(.subheadline)
            .foregroundStyle(Palette.inkTertiary)
        } else {
          Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
            ForEach(detail.recent) { run in
              GridRow {
                Text(run.when)
                  .foregroundStyle(Palette.inkTertiary)
                Text(run.summary)
                  .foregroundStyle(run.outcome == .failed ? Palette.ink : Palette.inkSecondary)
                  .lineLimit(1)
                  .truncationMode(.tail)
              }
            }
          }
          .font(.subheadline)
          .monospacedDigit()
        }
      }
    }
  }

  private var leaveOutMenu: some View {
    Menu("Leave Out") {
      Button(action: onChooseFilesToLeaveOut) {
        Text("Choose Files or Folders…")
        if let reason = detail.chooseFilesDisabledReason {
          Text(reason)
        }
      }
      .disabled(detail.chooseFilesDisabledReason != nil)
      Button("Leave Out by Name…", action: onLeaveOutByName)
    }
    .controlSize(.small)
    .fixedSize()
    .help("Choose files, folders or names to leave out of future backups")
  }

  /// "You left out:", each with **Bring Back** in a column of its own; a long list folds.
  @ViewBuilder
  private var userLeftOut: some View {
    let items = detail.userLeftOut
    let hiddenCount = Self.hiddenUserLeftOutCount(items.count, isShowingAll: isShowingAllLeftOut)
    Text("You left out:")
      .font(.subheadline)
      .foregroundStyle(Palette.inkSecondary)
      .padding(.top, 4)
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
      ForEach(items.prefix(items.count - hiddenCount)) { item in
        GridRow {
          Text(item.title)
            .font(.subheadline)
            .foregroundStyle(Palette.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(item.title)
          Button("Bring Back") { onBringBack(item.leaveOut) }
            .controlSize(.small)
            .help(item.bringBackHelp)
        }
      }
    }
    if hiddenCount > 0 {
      foldButton("and \(hiddenCount) more") { isShowingAllLeftOut = true }
    } else if Self.foldsUserLeftOut(items.count) {
      foldButton("Show fewer") { isShowingAllLeftOut = false }
    }
  }

  private func foldButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action)
      .buttonStyle(.plain)
      .font(.subheadline)
      .foregroundStyle(Palette.inkTertiary)
  }

  private func head(_ title: String) -> some View {
    Text(title)
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Palette.inkTertiary)
      .accessibilityAddTraits(.isHeader)
  }
}

extension BackupCardSections {
  /// Whether a "You left out:" list of `count` folds: hiding one or two would take a row to say
  /// so, so only from two past the visible count.
  nonisolated static func foldsUserLeftOut(_ count: Int) -> Bool {
    count >= visibleUserLeftOutCount + 2
  }

  /// How many of `count` left-out items hide behind "and N more"; 0 when the list shows all.
  nonisolated static func hiddenUserLeftOutCount(_ count: Int, isShowingAll: Bool) -> Int {
    isShowingAll || !foldsUserLeftOut(count) ? 0 : count - visibleUserLeftOutCount
  }

  /// Whether the list shows all after it changes from `old` to `new`: a short list resets to
  /// folded, and something just left out that the fold would hide opens it, so the user sees it.
  nonisolated static func isShowingAllUserLeftOut(
    after old: [LeftOutItem], _ new: [LeftOutItem], wasShowingAll: Bool
  ) -> Bool {
    guard foldsUserLeftOut(new.count) else { return false }
    if wasShowingAll { return true }
    let visible = new.prefix(visibleUserLeftOutCount)
    return new.contains { !old.contains($0) && !visible.contains($0) }
  }
}

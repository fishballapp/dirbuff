import AppKit
import SwiftUI

/// The menu-bar popover: the status sentence with the clean-up schedule, a callout for each folder
/// that needs the user (or the clean-up running now), and the licence at the foot. The
/// app hosts it in one item of a status menu, so an auto-hidden menu bar stays shown while it's open;
/// Open DirBuff, Settings… and Quit are that menu's own items under it.
public struct MenuBarView: View {
  public var state: PopoverState
  public var onFix: (_ folderID: Int64, Fix) -> Void
  public var onBuy: () -> Void
  public var onCheckLicence: () -> Void

  public init(
    state: PopoverState,
    onFix: @escaping (_ folderID: Int64, Fix) -> Void = { _, _ in },
    onBuy: @escaping () -> Void = {},
    onCheckLicence: @escaping () -> Void = {}
  ) {
    self.state = state
    self.onFix = onFix
    self.onBuy = onBuy
    self.onCheckLicence = onCheckLicence
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let run = state.run {
        runSection(run)
      } else {
        VStack(alignment: .leading, spacing: 2) {
          Text(state.headline).font(.headline)
          if let subheadline = state.subheadline {
            Text(subheadline).font(.subheadline).foregroundStyle(.secondary)
          }
        }
      }

      ForEach(state.needsYou) { item in
        callout(item).padding(.top, 10)
      }

      if let foot = state.foot {
        footRow(foot).padding(.top, 12)
      }
    }
    .padding(14)
    .frame(width: 340, alignment: .leading)
  }

  /// The clean-up running now. Every line has a fixed height and truncates at its tail, and the
  /// figures are tabular, so the item names changing don't move anything.
  private func runSection(_ run: PopoverRun) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text(runLead(run))
          .lineLimit(1)
          .layoutPriority(1)
        FolderPill(run.folderName, path: run.path)
      }
      .font(.headline)
      VStack(alignment: .leading, spacing: 4) {
        Text(run.current ?? " ")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
          .frame(height: 16, alignment: .leading)
        Capsule()
          .fill(Palette.ruleStrong)
          .frame(height: 5)
          .overlay(alignment: .leading) {
            GeometryReader { bar in
              Capsule()
                .fill(Palette.accentBlue)
                .frame(width: bar.size.width * run.fraction)
            }
          }
        Text(run.counts ?? " ")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .lineLimit(1)
          .frame(height: 16, alignment: .leading)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(runLead(run)) \(run.folderName)")
    .accessibilityValue(runAccessibilityValue(run))
  }

  /// What the run's headline says before the folder's pill.
  private func runLead(_ run: PopoverRun) -> String {
    if run.isRestoring { return "Restoring" }
    if run.isResuming { return "Resuming backup of" }
    return run.buff == .backup ? "Backing up" : "Clearing"
  }

  /// Spoken progress, carrying the resume reassurance directly in the value so VoiceOver reads it
  /// even when accessibility hints are off.
  private func runAccessibilityValue(_ run: PopoverRun) -> String {
    let reassurance = run.isResuming ? "After the update, nothing is re-uploaded" : nil
    return [run.counts, reassurance].compactMap(\.self).joined(separator: ", ")
  }

  /// Spans the popover's full width, edge to edge. Its headline names the folder in a pill, so the
  /// name reads as a folder.
  private func callout(_ item: NeedsYou) -> some View {
    HStack(alignment: .top, spacing: 10) {
      NeedsYouBadge(size: 20)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 3) {
        headline(item)
          .font(.headline)
          .foregroundStyle(Palette.amberText)
        Text(item.reason)
          .font(.subheadline)
          .foregroundStyle(Palette.inkSecondary)
        Button(item.fix.title) { onFix(item.id, item.fix) }
          .buttonStyle(.borderedProminent)
          .tint(Palette.accentBlue)
          .controlSize(.small)
          .padding(.top, 4)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.amberTint)
    .overlay(alignment: .top) { Palette.amberEdge.frame(height: 1) }
    .overlay(alignment: .bottom) { Palette.amberEdge.frame(height: 1) }
    .padding(.horizontal, -14)
  }

  /// "Can't clear [Projects]", or for folders that share a cause, "Can't back up [Documents] and 2
  /// more", which wraps rather than cut the folder's name.
  @ViewBuilder
  private func headline(_ item: NeedsYou) -> some View {
    if item.otherFolders > 0 {
      SentenceFlow(wordSpacing: 5, lineSpacing: 2) {
        ForEach(Array(item.lead.split(separator: " ").enumerated()), id: \.offset) {
          Text($0.element)
        }
        FolderPill(item.folderName, path: item.path)
        Text("and \(item.otherFolders) more")
      }
    } else {
      HStack(spacing: 5) {
        Text(item.lead)
        FolderPill(item.folderName, path: item.path)
      }
    }
  }

  /// The licence line and the button that acts on it: quiet while the trial has days to run.
  private func footRow(_ foot: PopoverFoot) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Divider()
      HStack(spacing: 8) {
        HStack(spacing: 0) {
          Text(foot.lead)
            .fontWeight(foot.isProminent ? .semibold : .regular)
            .foregroundStyle(foot.isProminent ? .primary : .secondary)
          Text(foot.rest).foregroundStyle(.secondary)
        }
        .font(.callout)
        .lineLimit(1)
        Spacer(minLength: 0)
        footButton(foot)
      }
      .padding(.top, 8)
    }
  }

  @ViewBuilder
  private func footButton(_ foot: PopoverFoot) -> some View {
    let button = Button(foot.buttonTitle, action: foot.isPurchase ? onBuy : onCheckLicence)
      .controlSize(.small)
    if foot.isProminent {
      button.buttonStyle(.borderedProminent)
    } else {
      button.buttonStyle(.bordered)
    }
  }
}

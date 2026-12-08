import SwiftUI

/// Leave Out by Name…: a name typed once, which every backup of the folder leaves out wherever it
/// is inside, and what's wrong with it while it can't be.
public struct LeaveOutNameSheet: View {
  public var state: LeaveOutNameSheetState
  public var onSave: (String) -> Void
  public var onCancel: () -> Void

  @State private var name: String
  /// Whether the name changed since the last failure came back.
  @State private var isEdited = false
  @FocusState private var isNameFocused: Bool

  public init(
    state: LeaveOutNameSheetState,
    name: String = "",
    onSave: @escaping (String) -> Void = { _ in },
    onCancel: @escaping () -> Void = {}
  ) {
    self.state = state
    self.onSave = onSave
    self.onCancel = onCancel
    self._name = State(initialValue: name)
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        // A long folder name puts the pill on a line of its own.
        SentenceFlow(wordSpacing: 6, lineSpacing: 2) {
          Text("Leave out by name in")
          FolderPill(state.folderName, path: state.folderPath)
        }
        .font(.headline)
        .foregroundStyle(Palette.ink)
        Text(
          "Every file or folder with this name anywhere inside is left out of future backups, matching exact spelling and case. Existing copies stay in your backup history."
        )
        .foregroundStyle(Palette.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)
      }

      Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
        GridRow {
          Text("Name").gridColumnAlignment(.trailing)
          TextField("e.g. target or .gradle", text: $name)
            .labelsHidden()
            .focused($isNameFocused)
            .disabled(state.isSaving)
            .onSubmit {
              if state.canSubmit(name) { onSave(name) }
            }
        }
      }

      HStack(spacing: 8) {
        if state.isSaving {
          ProgressView().controlSize(.small)
          Text("Saving…")
            .font(.subheadline)
            .foregroundStyle(Palette.inkTertiary)
        } else if let footnote = state.footnote(for: name, isEdited: isEdited) {
          Text(footnote)
            .font(.subheadline)
            .foregroundStyle(
              footnote == state.failure ? Palette.inkSecondary : Palette.inkTertiary
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        Button("Cancel", action: onCancel)
          .keyboardShortcut(.cancelAction)
          .disabled(state.isSaving)
        Button("Leave Out") { onSave(name) }
          .keyboardShortcut(.defaultAction)
          .disabled(!state.canSubmit(name))
      }
    }
    .padding(20)
    .frame(width: 460)
    .background(Palette.paper)
    .onAppear { isNameFocused = true }
    .onChange(of: name) { isEdited = true }
    .onChange(of: state.failure) { isEdited = false }
  }
}

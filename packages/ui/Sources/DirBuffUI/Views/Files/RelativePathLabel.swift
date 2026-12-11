import SwiftUI

/// A file or folder inside a backed-up folder: its name, and under it the folders it is in, each
/// one line, truncating in the middle so both ends of a long path show.
struct RelativePathLabel: View {
  var name: String
  /// Empty at the folder's top.
  var parent: String

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(name)
        .foregroundStyle(Palette.ink)
        .lineLimit(1)
        .truncationMode(.middle)
      if !parent.isEmpty {
        Text(parent)
          .font(.subheadline)
          .foregroundStyle(Palette.inkTertiary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
    }
  }
}

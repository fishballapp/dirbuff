import DirBuffCore
import Testing

@Suite struct BackupDefaultsExclusions {
  private let sampleHome = "/data/sample"

  @Test func homeExclusionsMatchOnlyFoldersStrictlyContainingEachTarget() {
    #expect(
      BackupDefaults.homeExclusions(inside: sampleHome, home: sampleHome).map(\.kind) == [
        .library, .bin, .cache, .photosLibrary, .photoBoothLibrary, .musicLibrary, .tvLibrary,
      ])
    #expect(
      BackupDefaults.homeExclusions(inside: "\(sampleHome)/Pictures", home: sampleHome).map(\.kind)
        == [.photosLibrary, .photoBoothLibrary])
    #expect(
      BackupDefaults.homeExclusions(inside: "\(sampleHome)/Music", home: sampleHome).map(\.path)
        == ["\(sampleHome)/Music/Music/Music Library.musiclibrary"])
    #expect(
      BackupDefaults.homeExclusions(inside: "\(sampleHome)/Movies/TV", home: sampleHome).map(
        \.path) == ["\(sampleHome)/Movies/TV/TV Library.tvlibrary"])
    #expect(
      BackupDefaults.homeExclusions(inside: "\(sampleHome)/Pictures2", home: sampleHome).isEmpty)
    #expect(
      BackupDefaults.homeExclusions(
        inside: "\(sampleHome)/Pictures/Photos Library.photoslibrary", home: sampleHome
      ).isEmpty)
    #expect(
      BackupDefaults.homeExclusions(
        inside: "\(sampleHome)/Pictures/Photo Booth Library", home: sampleHome
      ).isEmpty)
    #expect(
      BackupDefaults.homeExclusions(inside: "\(sampleHome)/Library", home: sampleHome).isEmpty)
    #expect(
      BackupDefaults.homeExclusions(inside: "\(sampleHome)/Documents", home: sampleHome).isEmpty)
    #expect(
      BackupDefaults.homeExclusions(inside: "/", home: sampleHome).map(\.kind) == [
        .library, .bin, .cache, .photosLibrary, .photoBoothLibrary, .musicLibrary, .tvLibrary,
      ])
  }

  @Test func pathContainmentIsComponentAwareAndHandlesTrailingSlashesAndRoot() {
    #expect(BackupDefaults.isPath("/data/sample/Library", inside: "/data/sample"))
    #expect(BackupDefaults.isPath("/data/sample/Library/", inside: "/data/sample/"))
    #expect(!BackupDefaults.isPath("/data/sample", inside: "/data/sample"))
    #expect(!BackupDefaults.isPath("/data/sample2/Library", inside: "/data/sample"))
    #expect(BackupDefaults.isPath("/data/sample", inside: "/"))
    #expect(!BackupDefaults.isPath("/", inside: "/"))

    #expect(BackupDefaults.isPath("/data/sample/Library", equalToOrInside: "/data/sample/Library"))
    #expect(BackupDefaults.isPath("/data/sample/Library/", equalToOrInside: "/data/sample/Library"))
    #expect(
      BackupDefaults.isPath("/data/sample/Library/Caches", equalToOrInside: "/data/sample/Library"))
    #expect(
      !BackupDefaults.isPath(
        "/data/sample/LibraryBackup", equalToOrInside: "/data/sample/Library"))
    #expect(!BackupDefaults.isPath("/data/sample", equalToOrInside: "/data/sample/Library"))
  }
}

@Suite struct LeaveOutValidation {
  @Test func normalisesValidPathsAndAcceptsHiddenAndSpecialNames() throws {
    #expect(try LeaveOut.path("/Projects/old.zip/").validated() == .path("Projects/old.zip"))
    #expect(
      try LeaveOut.path(".local//share/containers/").validated() == .path(".local/share/containers")
    )
    #expect(try LeaveOut.name(".cache").validated() == .name(".cache"))
    #expect(try LeaveOut.name("odd*[name]$HOME").validated() == .name("odd*[name]$HOME"))
    #expect(try LeaveOut.name("!bang").validated() == .name("!bang"))
    #expect(try LeaveOut.name("#hash").validated() == .name("#hash"))
    #expect(try LeaveOut.name("has inner space").validated() == .name("has inner space"))
  }

  @Test func rejectsEmptySurroundingSpaceNewlinesSlashesAndDotSegments() {
    #expect(throws: LeaveOutValidationError.empty) { try LeaveOut.name("").validated() }
    #expect(throws: LeaveOutValidationError.empty) { try LeaveOut.name("   ").validated() }
    #expect(throws: LeaveOutValidationError.hasSurroundingSpace) {
      try LeaveOut.name(" target").validated()
    }
    #expect(throws: LeaveOutValidationError.hasSurroundingSpace) {
      try LeaveOut.name("target ").validated()
    }
    #expect(throws: LeaveOutValidationError.hasNewline) {
      try LeaveOut.name("a\nb").validated()
    }
    #expect(throws: LeaveOutValidationError.hasNewline) {
      try LeaveOut.name("a\n\u{0301}b").validated()
    }
    #expect(throws: LeaveOutValidationError.nameWithSlash("a/b")) {
      try LeaveOut.name("a/b").validated()
    }
    #expect(throws: LeaveOutValidationError.nameWithSlash("a/\u{0301}b")) {
      try LeaveOut.name("a/\u{0301}b").validated()
    }
    #expect(throws: LeaveOutValidationError.reservedName) { try LeaveOut.name(".").validated() }
    #expect(throws: LeaveOutValidationError.reservedName) { try LeaveOut.name("..").validated() }

    #expect(throws: LeaveOutValidationError.empty) { try LeaveOut.path("").validated() }
    #expect(throws: LeaveOutValidationError.empty) { try LeaveOut.path("/").validated() }
    #expect(throws: LeaveOutValidationError.empty) { try LeaveOut.path("///").validated() }
    #expect(throws: LeaveOutValidationError.empty) { try LeaveOut.path("   ").validated() }
    #expect(throws: LeaveOutValidationError.hasSurroundingSpace) {
      try LeaveOut.path(" .cache").validated()
    }
    #expect(throws: LeaveOutValidationError.hasSurroundingSpace) {
      try LeaveOut.path("/.cache /").validated()
    }
    #expect(throws: LeaveOutValidationError.hasNewline) {
      try LeaveOut.path("a\nb").validated()
    }
    #expect(throws: LeaveOutValidationError.invalidPath) { try LeaveOut.path(".").validated() }
    #expect(throws: LeaveOutValidationError.invalidPath) {
      try LeaveOut.path("./.cache").validated()
    }
    #expect(throws: LeaveOutValidationError.invalidPath) {
      try LeaveOut.path("../outside").validated()
    }
    #expect(throws: LeaveOutValidationError.invalidPath) {
      try LeaveOut.path("a/../b").validated()
    }
  }
}

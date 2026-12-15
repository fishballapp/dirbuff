import DirBuffCore
import Foundation
import Testing

@testable import DirBuffKit

/// The walk that finds what restic can't see, and the patterns that tell restic what to leave out.
@Suite struct ExclusionsTests {
  @Test func aPatternMatchesOnlyTheNameOrPathItWasMadeFrom() {
    #expect(Exclusions.escaped("/data/a*b?[c]\\d") == "/data/a\\*b\\?\\[c\\]\\\\d")
    #expect(Exclusions.escaped("$HOME/x") == "$$HOME/x")
    #expect(Exclusions.escaped("#notes") == "\\#notes")
    #expect(Exclusions.escaped("!bang") == "\\!bang")
    #expect(Exclusions.escaped("plain name") == "plain name")
    // A combining mark after a metacharacter never swallows the escape.
    #expect(Exclusions.escaped("a*\u{0301}b") == "a\\*\u{0301}b")
    #expect(Exclusions.escaped("!\u{0301}bang") == "\\!\u{0301}bang")
  }

  @Test func theWalkFindsWhatTimeMachineSkipsAndGoesNowhereLeftOut() throws {
    let scratch = try Scratch()
    let root = try canonicalPath(of: scratch.folder("folder"))
    for path in [
      "kept.txt", "skipped.db", "skipped-folder/inside.db", "node_modules/skipped.db",
      "left/out/skipped.db", "Library/skipped.db",
    ] {
      try scratch.file("folder/" + path)
    }
    for path in [
      "skipped.db", "skipped-folder", "skipped-folder/inside.db", "node_modules/skipped.db",
      "left/out/skipped.db", "Library/skipped.db",
    ] {
      try setTimeMachineExclusion(on: URL(fileURLWithPath: root + "/" + path))
    }

    let exclusions = Exclusions.scan(
      root, leftOut: [.path("left/out"), .name("extra")], home: root, own: ["/elsewhere"])

    #expect(exclusions.found.onlyInICloud.isEmpty)
    #expect(
      exclusions.patterns
        == (BackupDefaults.leftOutNames + BackupDefaults.volumeMetadataNames).appending("extra")
        .sorted().map { Exclusions.escaped(root) + "/**/" + $0 }
        + [
          root + "/.Trash", root + "/.cache", root + "/Library",
          root + "/Movies/TV/TV Library.tvlibrary",
          root + "/Music/Music/Music Library.musiclibrary",
          root + "/Pictures/Photo Booth Library",
          root + "/Pictures/Photos Library.photoslibrary", root + "/left/out",
          root + "/skipped-folder", root + "/skipped.db",
        ].map(Exclusions.escaped))
  }

  @Test func aNameIsLeftOutOnlyBelowTheFolderAndLiterally() {
    #expect(
      Exclusions.namePattern("target", below: "/data/me/target/") == "/data/me/target/**/target")
    #expect(Exclusions.namePattern("!bang", below: "/data/me") == "/data/me/**/\\!bang")
    #expect(Exclusions.namePattern("#hash", below: "/") == "/**/\\#hash")
    #expect(
      Exclusions.namePattern("odd*[name]$HOME", below: "/data/a [b]")
        == "/data/a \\[b\\]/**/odd\\*\\[name\\]$$HOME")
    #expect(Exclusions.namePatterns("Cafe\u{0301}", below: "/data/me").count == 2)
    #expect(Exclusions.namePatterns("target", below: "/data/bad\nroot").isEmpty)
  }

  @Test func homesLibraryBinCacheAndMediaLibrariesAreLeftOutOnlyFromAFolderHoldingThem() {
    let home = "/data/me"
    func excluded(_ folder: String) -> [String] {
      Exclusions.excludedPaths(folder: folder, leftOut: [], home: home, own: [])
    }
    #expect(
      excluded(home) == [
        "/data/me/Library", "/data/me/.Trash", "/data/me/.cache",
        "/data/me/Pictures/Photos Library.photoslibrary",
        "/data/me/Pictures/Photo Booth Library",
        "/data/me/Music/Music/Music Library.musiclibrary",
        "/data/me/Movies/TV/TV Library.tvlibrary",
      ])
    #expect(excluded("/") == excluded(home))
    #expect(
      excluded("/data/me/Pictures") == [
        "/data/me/Pictures/Photos Library.photoslibrary",
        "/data/me/Pictures/Photo Booth Library",
      ])
    #expect(excluded("/data/me/Music") == ["/data/me/Music/Music/Music Library.musiclibrary"])
    #expect(excluded("/data/me/Movies") == ["/data/me/Movies/TV/TV Library.tvlibrary"])
    #expect(excluded("/data/me/Pictures2").isEmpty)
    #expect(excluded("/data/me/Pictures/Photos Library.photoslibrary").isEmpty)
    #expect(excluded("/data/me/Pictures/Photo Booth Library").isEmpty)
    #expect(excluded("/data/me/Library").isEmpty)
  }

  @Test func ownFoldersAndPathsLeftOutAreExcludedOnlyInsideTheFolder() {
    #expect(
      Exclusions.excludedPaths(
        folder: "/data/work/", leftOut: [.name("skip"), .path("Projects/old")], home: "/data/me",
        own: ["/data/work/cache", "/data/work2/cache", "/data/work", "/elsewhere"])
        == ["/data/work/cache", "/data/work/Projects/old"])
    #expect(
      Exclusions.excludedPaths(folder: "/", leftOut: [.path("tmp")], home: "/data/me", own: [])
        .last == "/tmp")
  }

  @Test func patternsWithLineBreaksAreDroppedFromTheExcludeFile() throws {
    let scratch = try Scratch()
    let root = try canonicalPath(of: scratch.folder("folder"))
    try scratch.file("folder/bad\nname.db")
    try setTimeMachineExclusion(on: URL(fileURLWithPath: root + "/bad\nname.db"))

    let exclusions = Exclusions.scan(
      root, leftOut: [.path("legacy\nrow"), .name("line\nbreak")], home: "/data/me", own: [])

    #expect(exclusions.patterns.allSatisfy { !$0.contains("\n") && !$0.contains("\r") })
    #expect(!exclusions.patterns.contains("row"))
    #expect(!exclusions.patterns.contains("name.db"))
  }

  @Test func aCancelledScanListsNoFolder() throws {
    let scratch = try Scratch()
    let root = try canonicalPath(of: scratch.folder("folder"))
    try scratch.file("folder/skipped.db")
    try setTimeMachineExclusion(on: URL(fileURLWithPath: root + "/skipped.db"))

    let exclusions = Exclusions.scan(
      root, leftOut: [], home: "/data/me", own: [], isCancelled: { true })

    #expect(exclusions.patterns.allSatisfy { !$0.hasSuffix("skipped.db") })
    #expect(
      Exclusions.scan(root, leftOut: [], home: "/data/me", own: []).patterns.contains(
        Exclusions.escaped(root + "/skipped.db")))
  }
}

extension Array {
  fileprivate func appending(_ element: Element) -> [Element] { self + [element] }
}

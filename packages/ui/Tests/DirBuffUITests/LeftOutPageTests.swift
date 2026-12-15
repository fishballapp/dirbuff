import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

/// A folder wearing Backup with `status`, found or not, as the app reports it: Backup's reading
/// comes from the database, so it is there while the folder is missing or unplugged too.
private func leftOutReport(
  path: String = "\(home)/Documents", status: BackupStatus = BackupStatus(lastRunAt: now),
  problem: FolderProblem? = nil
) -> FolderReport {
  let folder = Folder(id: 1, bookmark: Data(), path: path, createdAt: now)
  let wear = Wear(
    folderID: 1, settings: BackupSettings(), isPausedByLicence: false, lastRunAt: now)
  return FolderReport(
    folder: folder,
    location: problem.map { .failure($0) } ?? .success(URL(fileURLWithPath: path)),
    buffs: [.backup(wear, .success(status))])
}

private func page(
  path: String = "\(home)/Documents", leftOut: [LeaveOut] = [], walk: BackupWalk? = nil,
  problem: FolderProblem? = nil, ownFolders: [String] = [],
  pathExists: @escaping (String) -> Bool = { _ in true }
) throws -> LeftOutPageState {
  try #require(
    LeftOutPageState(
      leftOutReport(
        path: path, status: BackupStatus(lastRunAt: now, leftOut: leftOut, walk: walk),
        problem: problem),
      home: home, binName: "Bin", ownFolders: ownFolders, pathExists: pathExists))
}

private func found(_ count: Int, prefix: String = "f") -> BackupWalk.Found {
  BackupWalk.Found(
    totalCount: count,
    paths: (1...max(1, min(count, BackupWalk.storedPathLimit))).prefix(count).map {
      "\(prefix)\($0)"
    })
}

@Suite struct WhatTheUserLeftOut {
  @Test func pathsComeFirstAsFinderSortsThemThenNames() throws {
    let state = try page(leftOut: [
      .name("target"), .path("b/file10"), .name("build"), .path("b/file2"), .path("a.zip"),
    ])
    #expect(
      state.userLeftOut.map(\.title) == [
        "a.zip", "file2", "file10", "Everything called build", "Everything called target",
      ])
    #expect(state.userLeftOut[1].parent == "b")
    #expect(state.userLeftOut[1].tooltip == "b/file2")
    #expect(state.userLeftOut[1].bringBackHelp == "Back up b/file2 again")
    #expect(state.userLeftOut[3].bringBackHelp == "Back up everything called build again")
  }

  /// Show in Finder only for what is on disk, and never for a name.
  @Test func onlyWhatIsOnDiskCanBeShownInFinder() throws {
    let state = try page(
      leftOut: [.path("here"), .path("gone"), .name("build")],
      pathExists: { $0 == "\(home)/Documents/here" })
    #expect(
      state.userLeftOut.map(\.revealPath) == [nil, "\(home)/Documents/here", nil])
    #expect(state.isFolderAvailable)
  }

  @Test func foldsFromTenAfterEight() throws {
    let paths = (1...12).map { LeaveOut.path("p\($0)") }
    #expect(try page(leftOut: Array(paths.prefix(9))).userFold(isShowingAll: false) == .flat)
    #expect(
      try page(leftOut: Array(paths.prefix(10))).userFold(isShowingAll: false)
        == .folded(visible: 8, button: "and 2 more"))
    #expect(try page(leftOut: paths).userFold(isShowingAll: true) == .expanded(note: nil))
  }

  @Test func opensWhenWhatWasJustLeftOutWouldBeHidden() throws {
    let ten = try page(leftOut: (1...10).map { .path("p\($0)") }).userLeftOut
    let eleven = try page(leftOut: (1...10).map { .path("p\($0)") } + [.path("z")]).userLeftOut
    let earlier = try page(leftOut: (1...10).map { .path("p\($0)") } + [.path("a")]).userLeftOut
    #expect(LeftOutPageState.isShowingAllUserLeftOut(after: ten, eleven, wasShowingAll: false))
    // Sorted in among the first eight, it's seen without opening.
    #expect(!LeftOutPageState.isShowingAllUserLeftOut(after: ten, earlier, wasShowingAll: false))
    // Short again, it closes; long, it stays as it was.
    #expect(
      !LeftOutPageState.isShowingAllUserLeftOut(
        after: ten, Array(ten.prefix(9)), wasShowingAll: true))
    #expect(LeftOutPageState.isShowingAllUserLeftOut(after: ten, eleven, wasShowingAll: true))
  }
}

@Suite struct WhatDirBuffLeavesOut {
  @Test func showsOnlyGroupsWithSomethingInThemInFixedOrder() throws {
    let walk = BackupWalk(
      walkedAt: now, onlyInICloud: found(1), timeMachine: found(0), caches: found(2),
      buildFolders: found(3))
    let state = try page(path: home, walk: walk)
    #expect(state.groups.map(\.kind) == [.onlyInICloud, .homeDefaults, .caches, .buildFolders])
    #expect(state.groups.map(\.countLabel) == ["1 item", "7 items", "2 folders", "3 folders"])
    #expect(state.groups.map(\.isExpandedAtFirst) == [true, true, false, false])
    #expect(state.groups[0].subline == "Download it in Finder to include it in the next backup.")
    #expect(
      state.groups[3].subline
        == "Always skips node_modules, .venv, .next, .turbo, .terraform and __pycache__.")
  }

  @Test func homeListsItsDefaultsWithWhyAndTheSystemsWordForTheBin() throws {
    let group = try #require(try page(path: home).groups.first)
    #expect(group.kind == .homeDefaults)
    #expect(group.hasWhy)
    #expect(
      group.entries.map(\.title) == [
        "Library", "Bin", ".cache", "Photos Library.photoslibrary", "Photo Booth Library",
        "Music Library.musiclibrary", "TV Library.tvlibrary",
      ])
    #expect(
      group.entries.map(\.parent) == [
        "", ".Trash", "", "Pictures", "Pictures", "Music/Music", "Movies/TV",
      ])
    #expect(
      group.entries.map(\.why) == [
        "Apps' own files and settings", "Deleted items", "App and tool caches",
        "Needs Full Disk Access", "Needs Full Disk Access", "Needs Full Disk Access",
        "Needs Full Disk Access",
      ])
    #expect(group.fold(isShowingAll: false) == .flat)
  }

  @Test func aFolderHoldingOnlyMediaLibrariesCallsThemThat() throws {
    let music = try #require(try page(path: "\(home)/Music").groups.first)
    #expect(music.kind == .mediaLibraries)
    #expect(music.title == "Media libraries")
    #expect(music.entries.map(\.title) == ["Music Library.musiclibrary"])
    #expect(music.entries.map(\.parent) == ["Music"])
    // A sibling sharing the name's start doesn't hold it.
    #expect(try page(path: "\(home)/Pictures2").groups.isEmpty)
  }

  /// While the folder is on this Mac, a default that isn't there isn't listed, so every Finder
  /// button works; while it isn't, each is listed by where it would be, with no Finder button.
  @Test func homesDefaultsAreListedAsTheyAreOnDisk() throws {
    let available = try page(path: home, pathExists: { $0.hasSuffix("/Library") })
    #expect(available.groups.first?.entries.map(\.title) == ["Library"])
    #expect(available.groups.first?.entries.first?.revealPath == "\(home)/Library")
    let missing = try page(path: home, problem: .missing, pathExists: { _ in false })
    #expect(missing.groups.first?.entries.count == 7)
    #expect(missing.groups.first?.entries.allSatisfy { $0.revealPath == nil } == true)
  }

  /// A backup of the whole disk lists Home's defaults by their whole path inside it.
  @Test func theDisksTopListsHomesDefaultsByTheirWholePath() throws {
    let disk = try #require(try page(path: "/").groups.first)
    #expect(disk.entries.first?.title == "Library")
    #expect(disk.entries.first?.parent == "Users/me")
    #expect(disk.entries.first?.tooltip == "Users/me/Library")
    #expect(disk.entries.first?.revealPath == "\(home)/Library")
  }

  /// The app checks off the main actor exactly what the page would ask about, and nothing while
  /// the folder isn't on this Mac.
  @Test func asksAboutEveryPathItCouldShowInFinder() throws {
    let walk = BackupWalk(
      walkedAt: now, caches: BackupWalk.Found(totalCount: 1, paths: ["cache"]))
    let report = leftOutReport(
      path: home, status: BackupStatus(lastRunAt: now, leftOut: [.path("a.zip")], walk: walk))
    let asked = LeftOutPageState.pathsToCheck(report, home: home, binName: "Bin")
    #expect(asked.contains("\(home)/a.zip"))
    #expect(asked.contains("\(home)/cache"))
    #expect(asked.contains("\(home)/Library"))
    #expect(asked.contains("\(home)/Pictures/Photo Booth Library"))
    #expect(asked.count == 9)
    let unplugged = leftOutReport(
      path: home, status: BackupStatus(lastRunAt: now, walk: walk), problem: .unreachable)
    #expect(LeftOutPageState.pathsToCheck(unplugged, home: home, binName: "Bin").isEmpty)
  }

  @Test func dirBuffsOwnFilesAreListedWhereNoDefaultHoldsThem() throws {
    let own = "\(home)/Library/Caches/app.fishball.dirbuff"
    let library = try page(path: "\(home)/Library", ownFolders: [own, "/elsewhere"])
    #expect(library.groups.first?.entries.map(\.title) == ["app.fishball.dirbuff"])
    #expect(library.groups.first?.entries.first?.why == "DirBuff's own files")
    #expect(library.groups.first?.kind == .homeDefaults)
    // On Home, Library holds them already.
    let onHome = try page(path: home, ownFolders: [own])
    #expect(onHome.groups.first?.entries.contains { $0.why == "DirBuff's own files" } == false)
  }

  @Test func aWalkGroupFoldsAfterFiveFromSevenAndSaysWhenItHoldsOnlyTheFirstHundred() {
    func group(_ count: Int) -> LeftOutGroup {
      let stored = found(count)
      return LeftOutGroup(
        kind: .caches, totalCount: count,
        entries: stored.paths.map { LeftOutEntry(path: $0, revealPath: nil) })
    }
    #expect(group(6).fold(isShowingAll: false) == .flat)
    #expect(group(7).fold(isShowingAll: false) == .folded(visible: 5, button: "and 2 more"))
    #expect(group(100).fold(isShowingAll: false) == .folded(visible: 5, button: "and 95 more"))
    #expect(group(100).fold(isShowingAll: true) == .expanded(note: nil))
    #expect(
      group(240).fold(isShowingAll: false)
        == .folded(visible: 5, button: "Show first 100 of 240"))
    #expect(
      group(240).fold(isShowingAll: true)
        == .expanded(note: "Showing the first 100 of 240 folders."))
    #expect(group(240).countLabel == "240 folders")
  }
}

@Suite struct AlwaysLeftOut {
  private let systemFiles =
    "Finder and macOS system files: .DS_Store, .Spotlight-V100, .fseventsd, .Trashes, .DocumentRevisions-V100."

  @Test func beforeTheFirstWalkItSaysWhatWillAppear() throws {
    let footer = try page().footer
    #expect(footer.heading == nil)
    #expect(
      footer.lines.map(\.text) == [
        "Matched items will appear here after the first backup finishes.",
        systemFiles,
        "Build and tool folders: node_modules, .venv, .next, .turbo, .terraform, __pycache__.",
        "Also skipped automatically: files only in iCloud, Time Machine exclusions and caches (CACHEDIR.TAG).",
      ])
    #expect(footer.lines.map(\.isLead) == [true, false, false, false])
    // Home's defaults are known before the first backup, and head the footer.
    #expect(try page(path: home).footer.heading == "Always left out")
  }

  @Test func afterAWalkItNamesWhatItFoundNoneOf() throws {
    let walk = BackupWalk(walkedAt: now, timeMachine: found(1))
    #expect(
      try page(walk: walk).footer.lines.map(\.text) == [
        systemFiles,
        "None found in the last backup: files only in iCloud, caches (CACHEDIR.TAG) and build folders (node_modules, .venv, .next, .turbo, .terraform, __pycache__).",
      ])
    #expect(
      try page(walk: BackupWalk(walkedAt: now, onlyInICloud: found(2), timeMachine: found(1)))
        .footer.lines.last?.text
        == "None found in the last backup: caches (CACHEDIR.TAG) and build folders (node_modules, .venv, .next, .turbo, .terraform, __pycache__)."
    )
    let everything = BackupWalk(
      walkedAt: now, onlyInICloud: found(1), timeMachine: found(1), caches: found(1),
      buildFolders: found(1))
    #expect(try page(walk: everything).footer.lines.map(\.text) == [systemFiles])
    // An empty walk is still a walk.
    #expect(try page(walk: BackupWalk(walkedAt: now)).footer.lines.count == 2)
  }

  @Test func listsJoinWithAndAndNoOxfordComma() {
    #expect(listed(["a"]) == "a")
    #expect(listed(["a", "b"]) == "a and b")
    #expect(listed(["a", "b", "c"]) == "a, b and c")
  }
}

@Suite struct AFolderThatIsntOnThisMac {
  @Test func saysWhyAndShowsTheLastBackupsFindingsWithNoFinderButton() throws {
    let walk = BackupWalk(walkedAt: now, caches: found(1))
    let unplugged = try page(
      path: "/Volumes/T7 Shuttle/Exports", leftOut: [.path("Proxies")], walk: walk,
      problem: .unreachable)
    #expect(!unplugged.isFolderAvailable)
    #expect(
      unplugged.unavailableNote
        == "T7 Shuttle isn't connected. Showing what the last backup left out.")
    #expect(unplugged.chooseFilesDisabledReason == "T7 Shuttle isn't connected.")
    #expect(unplugged.userLeftOut.first?.revealPath == nil)
    #expect(unplugged.groups.first?.entries.first?.revealPath == nil)
  }

  @Test func eachProblemHasItsOwnWords() throws {
    #expect(try page(problem: .missing).unavailableNote == "DirBuff can't find this folder.")
    #expect(
      try page(walk: BackupWalk(walkedAt: now), problem: .noAccess).unavailableNote
        == "DirBuff doesn't have access to this folder. Showing what the last backup left out.")
    #expect(
      try page(path: "\(home)/Exports", problem: .unreachable).chooseFilesDisabledReason
        == "The drive isn't connected.")
    #expect(try page().unavailableNote == nil)
    #expect(try page().chooseFilesDisabledReason == nil)
  }

  @Test func aFolderNoLongerWearingBackupHasNoPage() {
    let folder = Folder(id: 1, bookmark: Data(), path: "\(home)/Documents", createdAt: now)
    let report = FolderReport(
      folder: folder, location: .success(URL(fileURLWithPath: folder.path)), buffs: [])
    #expect(LeftOutPageState(report) == nil)
  }
}

@Suite struct BackupCardAtRest {
  private func card(_ status: BackupStatus, problem: FolderProblem? = nil) throws -> BuffCard {
    let report = leftOutReport(status: status, problem: problem)
    let shelf = MainState(
      reports: [report], licence: .licensed, now: now, calendar: calendar, binName: "Bin",
      home: home, startupVolumeName: "Macintosh HD")
    let page = try #require(
      FolderPageState(
        folderID: 1, reports: [report], shelf: shelf, now: now, calendar: calendar,
        binName: "Bin", home: home))
    return try #require(page.cards.first { $0.buff == .backup })
  }

  /// Files only in iCloud are What's Left Out's to list: the row, the card and Finder say only
  /// when it was backed up.
  @Test func saysOnlyWhenItWasBackedUp() throws {
    let walk = BackupWalk(walkedAt: now, onlyInICloud: found(120))
    let atRest = try card(
      BackupStatus(lastRunAt: now, lastSuccessAt: now.addingTimeInterval(-12 * 60), walk: walk))
    #expect(atRest.headline == FolderSentence("Backed up 12 min ago"))
    #expect(atRest.detail == FolderSentence("Changes are backed up within an hour of being made."))
  }

  /// What's Left Out… sits on the card in every state, before the first backup and while the
  /// folder is missing too.
  @Test func offersWhatsLeftOutInEveryState() throws {
    #expect(try card(BackupStatus(lastRunAt: now)).backup != nil)
    #expect(try card(BackupStatus(lastRunAt: now), problem: .missing).backup != nil)
  }
}

@Suite struct LeaveOutByNameDefaults {
  @Test func everyNameLeftOutByDefaultIsAlreadyLeftOut() {
    for name in [
      "node_modules", "__pycache__", ".DS_Store", ".Spotlight-V100", ".fseventsd", ".Trashes",
      ".DocumentRevisions-V100",
    ] {
      #expect(
        LeaveOutNameSheetState.problem(for: name, existing: []) == "Already left out by default.")
    }
    #expect(LeaveOutNameSheetState.problem(for: ".Trash", existing: []) == nil)
  }
}

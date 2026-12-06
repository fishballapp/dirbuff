import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

/// Temporary sandbox folders created under `FileManager.default.temporaryDirectory` for each test.
private struct TestFolders {
  let root: URL
  let plain: URL
  let desktop: URL
  let downloads: URL
  let projects: URL
  let archive: URL

  init() throws {
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("dirbuff-finder-\(UUID().uuidString)", isDirectory: true)
    plain = base.appendingPathComponent("Scratch", isDirectory: true)
    desktop = base.appendingPathComponent("Desktop", isDirectory: true)
    downloads = base.appendingPathComponent("Downloads", isDirectory: true)
    projects = base.appendingPathComponent("Projects", isDirectory: true)
    archive = base.appendingPathComponent("Archive", isDirectory: true)
    for folder in [plain, desktop, downloads, projects, archive] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    root = base
  }

  func cleanUp() {
    try? FileManager.default.removeItem(at: root)
  }
}

private func makeSnapshot(
  _ reports: [FolderReport],
  protected: [URL] = [],
  licence: Licence = .licensed,
  working: Set<Int64> = []
) -> FinderSnapshot {
  let states = FolderState.all(
    reports,
    licence: licence,
    working: working,
    now: now,
    calendar: calendar,
    binName: "Bin",
    home: home
  )
  return FinderSnapshot(
    folders: states,
    licence: licence,
    protectedFolderPaths: protected.map(\.path),
    binName: "Bin"
  )
}

@Suite struct FinderBadges {
  @Test func needsYouWorkingAndPausedBadgesFollowFolderState() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    let needsYouReport = report(
      1,
      path: folders.projects.path,
      problem: .noAccess,
      accessLostAt: now - 3 * oneDay - 60
    )
    let workingReport = report(
      2,
      path: folders.downloads.path,
      dueNow: [item("a")]
    )
    let pausedReport = report(
      3,
      path: folders.archive.path,
      problem: .unreachable
    )

    // A folder on an unplugged drive needs nothing, so it keeps the mark at rest.
    let snapshot = makeSnapshot(
      [needsYouReport, workingReport, pausedReport],
      working: [2]
    )

    #expect(snapshot.badge(for: folders.projects) == .needsYou)
    #expect(snapshot.badge(for: folders.downloads) == .working)
    #expect(snapshot.badge(for: folders.archive) == .atRest)
  }

  @Test func marksAreHiddenWheneverLicenceDoesNotAllowCleaning() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    let downloadsReport = report(1, path: folders.downloads.path)
    let projectsReport = report(2, path: folders.projects.path, problem: .noAccess)
    let turnedOffReport = report(
      3,
      path: folders.archive.path,
      wearsTemporary: false,
      isPausedByLicence: true
    )

    for inactiveLicence in [Licence.trialEnded, .ended(paidThrough: now), .paused] {
      let snapshot = makeSnapshot(
        [downloadsReport, projectsReport, turnedOffReport],
        licence: inactiveLicence
      )
      #expect(snapshot.badge(for: folders.downloads) == nil)
      #expect(snapshot.badge(for: folders.projects) == nil)
      #expect(snapshot.badge(for: folders.archive) == nil)
      #expect(snapshot.folders.count == 3)
    }

    for activeLicence in [Licence.trial(daysLeft: 5), .licensed, .kept(paidThrough: now)] {
      let snapshot = makeSnapshot([downloadsReport], licence: activeLicence)
      #expect(snapshot.badge(for: folders.downloads) == .atRest)
    }
  }

  @Test func badgeIdentifiersAreDistinctForEachMark() {
    #expect(Set(MarkState.allCases.map(\.badgeIdentifier)).count == MarkState.allCases.count)
  }
}

@Suite struct FinderSnapshots {
  @Test func badgeChangesReportAddedChangedAndRemovedMarks() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    let before = makeSnapshot([
      report(1, path: folders.downloads.path),
      report(2, path: folders.projects.path),
    ])
    let after = makeSnapshot([
      report(1, path: folders.downloads.path, problem: .noAccess),
      report(3, path: folders.archive.path),
    ])

    let changes = after.badgeChanges(from: before)
    let byPath = Dictionary(uniqueKeysWithValues: changes.map { ($0.path, $0.mark) })
    #expect(byPath[resolvedFinderPath(folders.downloads.path)] == .some(.needsYou))
    #expect(byPath[resolvedFinderPath(folders.projects.path)] == .some(nil))
    #expect(byPath[resolvedFinderPath(folders.archive.path)] == .some(.atRest))
  }

  @Test func equalSnapshotsEncodeToIdenticalSortedKeyBytes() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    let snapshot = makeSnapshot(
      [report(1, path: folders.downloads.path)],
      protected: [folders.desktop]
    )
    let first = try #require(snapshot.encoded())
    let second = try #require(FinderSnapshot.decode(first).encoded())
    #expect(first == second)
    #expect(FinderSnapshot.decode(first) == snapshot)
  }
}

@Suite struct FinderMenus {
  @Test func protectedFolderDisablesTemporaryWithReason() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    let library = folders.plain.deletingLastPathComponent().appendingPathComponent("Library")
    let snapshot = makeSnapshot([], protected: [library])
    let menu = snapshot.menu(for: library)
    #expect(menu.title == "DirBuff: Add Buff")
    #expect(
      menu.items.first
        == FinderMenuItem(
          title: "Temporary",
          subtitle: "Library is protected. DirBuff never clears it.",
          buff: .temporary,
          action: nil,
          isEnabled: false
        ))
  }

  @Test func protectedFolderStillTakesBackup() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    let library = folders.plain.deletingLastPathComponent().appendingPathComponent("Library")
    let menu = makeSnapshot([], protected: [library]).menu(for: library)
    #expect(menu.items[1].action == .addBackup)
    #expect(menu.items[1].isEnabled)
  }

  @Test func addingBackupWhileEveryBuffIsPausedOpensSettings() {
    #expect(FinderAction.addBackup.opensSettings(under: .trialEnded))
    #expect(!FinderAction.addBackup.opensSettings(under: .licensed))
    #expect(!FinderAction.takeBackupOff.opensSettings(under: .trialEnded))
  }

  @Test func addBuffItemsStayEnabledWhenLicenceDoesNotAllowCleaning() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    for inactiveLicence in [Licence.trialEnded, .ended(paidThrough: now), .paused] {
      let snapshot = makeSnapshot([], licence: inactiveLicence)
      let menu = snapshot.menu(for: folders.plain)
      #expect(menu.title == "DirBuff: Add Buff")
      #expect(menu.items.first?.isEnabled == true)
      #expect(menu.items.first?.action == .addTemporary)
    }
  }
}

@Suite struct FinderActions {
  @Test func finderActionURLsRoundTrip() throws {
    let folders = try TestFolders()
    defer { folders.cleanUp() }

    for action in FinderAction.allCases {
      let url = try #require(action.url(for: folders.downloads))
      let parsed = try #require(FinderAction.parse(url))
      #expect(parsed.action == action)
      #expect(parsed.folder.path == folders.downloads.path)
    }
  }

  @Test func unknownURLsAreIgnored() throws {
    let unknownHost = try #require(URL(string: "dirbuff://sort?path=/tmp"))
    let missingPath = try #require(URL(string: "dirbuff://folder"))
    #expect(FinderAction.parse(unknownHost) == nil)
    #expect(FinderAction.parse(missingPath) == nil)
  }

  @Test func addingBuffWhenLicenceDoesNotAllowCleaningOpensSettingsInstead() {
    for inactiveLicence in [Licence.trialEnded, .ended(paidThrough: now), .paused] {
      #expect(FinderAction.addTemporary.opensSettings(under: inactiveLicence))
      #expect(!FinderAction.takeTemporaryOff.opensSettings(under: inactiveLicence))
      #expect(!FinderAction.change.opensSettings(under: inactiveLicence))
      #expect(!FinderAction.whatsClearedNext.opensSettings(under: inactiveLicence))
      #expect(!FinderAction.openFolder.opensSettings(under: inactiveLicence))
    }

    for activeLicence in [Licence.trial(daysLeft: 5), .licensed, .kept(paidThrough: now)] {
      for action in FinderAction.allCases {
        #expect(!action.opensSettings(under: activeLicence))
      }
    }
  }
}

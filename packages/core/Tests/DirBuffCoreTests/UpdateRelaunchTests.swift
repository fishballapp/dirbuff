import DirBuffCore
import Foundation
import Testing

@Suite struct UpdateRelaunchTests {
  private let noon = Date(timeIntervalSinceReferenceDate: 800_000_000)

  @Test func withNothingRunningSparkleRelaunchesAtOnceAndNothingNewStarts() {
    var relaunch = UpdateRelaunch()

    #expect(relaunch.begin(running: .nothing, isChangingKey: false) == .relaunchNow)
    #expect(relaunch.isUnderWay)
    #expect(relaunch.stopped.isEmpty)
  }

  @Test func aRunningBackupIsStoppedAndKeptToResume() {
    var relaunch = UpdateRelaunch()

    #expect(
      relaunch.begin(running: .backup(folderID: 7), isChangingKey: false)
        == .relaunchWhenIdle(stopping: .backup(folderID: 7)))
    #expect(relaunch.stopped == [7])
  }

  @Test func theUpkeepOrCheckIsStoppedAndNoFolderIsKept() {
    var relaunch = UpdateRelaunch()

    #expect(
      relaunch.begin(running: .upkeepOrCheck, isChangingKey: false)
        == .relaunchWhenIdle(stopping: .upkeepOrCheck))
    #expect(relaunch.stopped.isEmpty)
  }

  @Test func aChangeOfTheKeyIsWaitedForNotStopped() {
    var relaunch = UpdateRelaunch()

    #expect(
      relaunch.begin(running: .nothing, isChangingKey: true)
        == .relaunchWhenIdle(stopping: .nothing))
  }

  @Test func callingOffForgetsOnlyWhatThisRelaunchStoppedAndLetsWorkGoOn() {
    var relaunch = UpdateRelaunch()
    _ = relaunch.relaunched(pending: [3: noon], following: [3, 7], now: noon)
    _ = relaunch.begin(running: .backup(folderID: 7), isChangingKey: false)

    #expect(relaunch.callOff() == [7])
    #expect(!relaunch.isUnderWay)
    #expect(relaunch.stopped.isEmpty)
    // A resumed folder's own resume isn't this relaunch's to undo.
    #expect(relaunch.resuming == [3])
  }

  @Test func onlyPendingFoldersStillFollowedResumeWhileUnpluggedOnesStayPersisted() {
    var relaunch = UpdateRelaunch()
    let pending: [Int64: Date] = [1: noon, 4: noon]

    let first = relaunch.relaunched(pending: pending, following: [1, 2, 3], now: noon)
    #expect(first.owed == [1])
    #expect(first.kept == pending)
    #expect(relaunch.resuming == [1])

    // A second reload while folder 1 is still pending doesn't re-owe it; when folder 4's disk
    // returns later, folder 4 resumes too.
    let second = relaunch.relaunched(pending: first.kept, following: [1, 2, 3, 4], now: noon)
    #expect(second.owed == [4])
    #expect(relaunch.resuming == [1, 4])
  }

  @Test func expiredPendingMarkersAreDroppedAndSignOutClearsResumingUntilSignIn() {
    var relaunch = UpdateRelaunch()
    let stale = noon.addingTimeInterval(-UpdateRelaunch.resumeLifetime)
    let fresh = noon.addingTimeInterval(-60)

    let afterLaunch = relaunch.relaunched(
      pending: [1: stale, 2: fresh], following: [1, 2], now: noon)
    #expect(afterLaunch.owed == [2])
    #expect(afterLaunch.kept == [2: fresh])
    #expect(relaunch.resuming == [2])

    // Signing out stops following every folder; signing back in within the window resumes again.
    let signedOut = relaunch.relaunched(pending: afterLaunch.kept, following: [], now: noon)
    #expect(signedOut.owed.isEmpty)
    #expect(signedOut.kept == [2: fresh])
    #expect(relaunch.resuming.isEmpty)

    let signedBackIn = relaunch.relaunched(pending: signedOut.kept, following: [2], now: noon)
    #expect(signedBackIn.owed == [2])
    #expect(relaunch.resuming == [2])
  }

  @Test func aResumedFolderStopsResumingWhenItsBackupEndsHoweverItEnds() {
    var relaunch = UpdateRelaunch()
    _ = relaunch.relaunched(pending: [1: noon, 2: noon], following: [1, 2], now: noon)

    let forgotSaved = relaunch.backupEnded(1, isCancelled: false)
    let forgotCancelled = relaunch.backupEnded(2, isCancelled: true)
    #expect(forgotSaved)
    #expect(forgotCancelled)
    #expect(relaunch.resuming.isEmpty)
  }

  @Test func aBackupThatFinishedAfterTheUpdateClickIsNotKeptToResume() {
    var relaunch = UpdateRelaunch()
    _ = relaunch.begin(running: .backup(folderID: 7), isChangingKey: false)

    let forgot = relaunch.backupEnded(7, isCancelled: false)
    #expect(forgot)
    #expect(relaunch.stopped.isEmpty)
    #expect(relaunch.resuming.isEmpty)
  }

  @Test func aResumedBackupStoppedByAnotherUpdateStaysResuming() {
    var relaunch = UpdateRelaunch()
    _ = relaunch.relaunched(pending: [1: noon], following: [1], now: noon)
    _ = relaunch.begin(running: .backup(folderID: 1), isChangingKey: false)

    let forgot = relaunch.backupEnded(1, isCancelled: true)
    #expect(!forgot)
    #expect(relaunch.resuming == [1])
    #expect(relaunch.stopped == [1])
  }
}

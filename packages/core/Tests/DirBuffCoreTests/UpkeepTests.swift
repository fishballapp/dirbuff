import DirBuffCore
import Testing

@Suite struct Upkeep {
  /// Whether `upkeepThenCheck` reported both done, and whether it ran the check.
  private func run(_ upkeep: UpkeepOutcome, isCheckDone: Bool = true) async -> (
    isDone: Bool, didCheck: Bool
  ) {
    var didCheck = false
    let isDone = await upkeepThenCheck(
      { upkeep },
      check: {
        didCheck = true
        return isCheckDone
      })
    return (isDone, didCheck)
  }

  @Test func aFailedUpkeepStillRunsTheCheckAndStaysOwed() async {
    let result = await run(.failed)
    #expect(result.didCheck)
    #expect(!result.isDone)
  }

  @Test func aStoppedUpkeepRunsNoCheck() async {
    let result = await run(.stopped)
    #expect(!result.didCheck)
    #expect(!result.isDone)
  }

  @Test func bothDoneOnlyWhenTheCheckRanToItsEnd() async {
    #expect(await run(.done) == (true, true))
    #expect(await run(.done, isCheckDone: false) == (false, true))
  }
}

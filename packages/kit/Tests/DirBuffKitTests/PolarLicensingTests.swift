import DirBuffKit
import Foundation
import Testing

private func makePolar(_ handler: @escaping StubNetwork.Handler) -> PolarLicensing {
  PolarLicensing(
    api: URL(fileURLWithPath: "/"), organizationID: "org", session: StubNetwork.session(handler))
}

@Suite struct PolarLicensingTests {
  @Test func activatingSendsThisMacAndReturnsTheActivation() async throws {
    let lastBody = Locked<Data>(Data())
    let polar = makePolar { request in
      lastBody.withValue { $0 = request.body }
      return .json(200, #"{"id": "a1", "license_key": {"status": "granted"}}"#)
    }

    #expect(try await polar.activate(key: "DIRBUFF-1", label: "Studio", machine: "m1") == "a1")
    let sent =
      try #require(
        JSONSerialization.jsonObject(with: lastBody.withValue { $0 }) as? [String: Any])
    #expect(sent["organization_id"] as? String == "org")
    #expect(sent["label"] as? String == "Studio")
    #expect(sent["conditions"] as? [String: String] == ["machine": "m1"])
  }

  @Test(arguments: [
    (
      403, #"{"detail": "License key activation limit already reached"}"#,
      PolarLicensing.Failure.activationLimitReached
    ),
    (403, #"{"detail": "License key is no longer active."}"#, .keyNotActive),
    (404, #"{"detail": "Not found"}"#, .keyNotFound),
    (429, "", .unreachable),
    (502, "", .unreachable),
  ])
  func activatingFailsAsPolarSays(status: Int, body: String, failure: PolarLicensing.Failure)
    async
  {
    let polar = makePolar { _ in .json(status, body) }
    await #expect(throws: failure) {
      try await polar.activate(key: "DIRBUFF-1", label: "Studio", machine: "m1")
    }
  }

  @Test(arguments: [
    (200, #"{"status": "granted"}"#, PolarLicensing.Verdict.granted),
    (200, #"{"status": "revoked"}"#, .ended),
    (404, #"{"detail": "License key is no longer active."}"#, .ended),
    (404, #"{"detail": "License key does not match required conditions"}"#, .ended),
  ])
  func validatingReadsPolarsVerdict(status: Int, body: String, verdict: PolarLicensing.Verdict)
    async throws
  {
    let lastBody = Locked<Data>(Data())
    let polar = makePolar { request in
      lastBody.withValue { $0 = request.body }
      return .json(status, body)
    }

    #expect(
      try await polar.validate(key: "DIRBUFF-1", activationID: "a1", machine: "m1") == verdict)
    let sent =
      try #require(
        JSONSerialization.jsonObject(with: lastBody.withValue { $0 }) as? [String: Any])
    #expect(sent["activation_id"] as? String == "a1")
    #expect(sent["conditions"] as? [String: String] == ["machine": "m1"])
  }

  @Test(arguments: [429, 500])
  func aRateLimitOrServerErrorIsNoVerdict(status: Int) async {
    let polar = makePolar { _ in .reply(status) }
    await #expect(throws: PolarLicensing.Failure.unreachable) {
      try await polar.validate(key: "DIRBUFF-1", activationID: "a1", machine: "m1")
    }
  }

  @Test(arguments: [204, 404])
  func deactivatingSucceedsWhenTheActivationIsGone(status: Int) async throws {
    let polar = makePolar { _ in .reply(status) }
    try await polar.deactivate(key: "DIRBUFF-1", activationID: "a1")
  }

  @Test(arguments: [429, 500])
  func deactivatingFailsAsUnreachableOnServerErrors(status: Int) async {
    let polar = makePolar { _ in .reply(status) }
    await #expect(throws: PolarLicensing.Failure.unreachable) {
      try await polar.deactivate(key: "DIRBUFF-1", activationID: "a1")
    }
  }

  @Test func networkErrorsNeverEndALicence() async {
    let polar = makePolar { _ in .failure(.notConnectedToInternet) }
    await #expect(throws: PolarLicensing.Failure.unreachable) {
      try await polar.activate(key: "DIRBUFF-1", label: "Studio", machine: "m1")
    }
    await #expect(throws: PolarLicensing.Failure.unreachable) {
      try await polar.validate(key: "DIRBUFF-1", activationID: "a1", machine: "m1")
    }
    await #expect(throws: PolarLicensing.Failure.unreachable) {
      try await polar.deactivate(key: "DIRBUFF-1", activationID: "a1")
    }
  }
}

import DirBuffCore
import Foundation
import Testing

@testable import DirBuffUI

private let paidThrough = Date(timeIntervalSince1970: 1_800_000_000)

@Suite struct LicenceWording {
  @Test func showsWhereTheLicenceStandsUntilItIsBought() {
    #expect(Licence.trial(daysLeft: 9).line?.text == "Trial · 9 days left")
    #expect(Licence.trial(daysLeft: 1).line?.text == "Trial ends tomorrow")
    #expect(Licence.trial(daysLeft: 0).line?.text == "Trial ends today")
    #expect(Licence.licensed.line == nil)
    #expect(Licence.trialEnded.line?.action == .buy)
    #expect(Licence.ended(paidThrough: paidThrough).line?.action == .renew)
    #expect(Licence.kept(paidThrough: paidThrough).line?.action == .renew)
    #expect(Licence.paused.line?.action == .checkNow)
  }

  @Test func showsOnlyTheEndOfTheKey() {
    #expect(
      Licence.licensed.status(key: "DIRBUFF-9AD0419A-F40AE9E63D8D") == "Licensed · ****-E63D8D")
  }

  @Test func refusesTemporaryOnlyWhileTheFoldersArePlain() {
    #expect(
      Licence.trialEnded.refusal
        == "Your trial has ended. Buy DirBuff to make folders Temporary again.")
    #expect(Licence.ended(paidThrough: paidThrough).refusal != nil)
    #expect(Licence.paused.refusal == nil)
    #expect(Licence.trial(daysLeft: 3).refusal == nil)
  }
}

@Suite struct LocalPrice {
  private let english = Locale(identifier: "en_US")

  private func price(_ timeZone: String, _ locale: Locale) -> String {
    guard let zone = TimeZone(identifier: timeZone) else {
      Issue.record("No time zone \(timeZone)")
      return ""
    }
    return Pricing.yearly(timeZone: zone, locale: locale)
  }

  @Test func quotesPoundsInTheUK() {
    #expect(price("Europe/London", english) == "£10")
    #expect(price("Europe/Jersey", english) == "£10")
  }

  @Test func quotesEurosInTheEurozone() {
    #expect(price("Europe/Paris", english) == "€10")
    #expect(price("Europe/Dublin", english) == "€10")
  }

  @Test func quotesDollarsEverywhereElse() {
    #expect(price("America/New_York", english) == "$10")
    #expect(price("Asia/Hong_Kong", english) == "$10")
    // Switzerland and Sweden aren't in the eurozone: Polar charges them dollars.
    #expect(price("Europe/Zurich", english) == "$10")
    #expect(price("Europe/Stockholm", english) == "$10")
  }

  @Test func writesThePriceTheReadersWay() {
    // The narrow symbol keeps a British reader's dollars "$10", not "US$10".
    #expect(price("America/New_York", Locale(identifier: "en_GB")) == "$10")
    let german = price("Europe/Berlin", Locale(identifier: "de_DE"))
    #expect(german.hasPrefix("10") && german.hasSuffix("€"))
  }
}

import CryptoKit
import DirBuffCLICore
import Foundation

/// Computes and verifies stateless confirmation tokens for consequential operations.
///
/// The token is derived from the normalized command, its parameters, and the stable facts that
/// make the action consequential (such as affected folders, current settings, Google account, and
/// pending backup deletions) — never volatile counts or progress. If any stable fact changes
/// between the preview call and the confirmed call, the token no longer matches and the server
/// returns fresh consequences.
public enum CLIConfirmation {
  public static func token(command: String, facts: [String: JSONValue]) -> String {
    let payload: JSONValue = .object([
      "command": .string(command),
      "facts": .object(facts),
    ])
    let data = (try? CLICoding.encoder(pretty: false).encode(payload)) ?? Data()
    let digest = SHA256.hash(data: data)
    return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  /// Throws `confirmation_required` with consequences and a stateless token unless `providedToken`
  /// matches the recomputed token for `command` + `facts`.
  public static func require(
    providedToken: String?,
    command: String,
    facts: [String: JSONValue],
    consequences: [String],
    nextBaseArgv: [String]
  ) throws {
    let expected = token(command: command, facts: facts)
    if let providedToken, providedToken == expected {
      return
    }
    let message: String =
      if providedToken == nil {
        "Confirmation required before running '\(command)'. Review the consequences with the user and re-run with --confirm \(expected)."
      } else {
        "Confirmation token did not match the current state for '\(command)'. Review the updated consequences and re-run with --confirm \(expected)."
      }
    throw CLIErrorPayload(
      code: .confirmationRequired,
      message: message,
      hint: "Present the consequences to the user, then re-run the command in 'next'.",
      consequences: consequences,
      confirmToken: expected,
      next: nextBaseArgv + ["--confirm", expected])
  }
}

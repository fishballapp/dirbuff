import Foundation

/// Wire protocol version spoken between the bundled `dirbuff` binary and `DirBuff.app`.
public enum CLIProtocol {
  public static let version = 1
  public static let maxFrameBytes = 1_048_576
  public static let maxResponseFrameBytes = 16 * 1_048_576
  public static let maxWaitSeconds: Double = 3600
  public static let defaultWaitSeconds: Double = 20
  public static let defaultJobWaitSeconds: Double = 30
  public static let defaultConnectTimeoutSeconds: Double = 5
}

/// Stable, machine-readable process exit codes for agents.
public enum CLIExitCode: Int32, Sendable, CaseIterable, Codable {
  case ok = 0
  case failed = 1
  case invalidInput = 2
  case notFoundOrConflict = 3
  case authOrAccess = 4
  case unavailable = 5

  public var description: String {
    switch self {
    case .ok: "Success"
    case .failed: "Operational or runtime error"
    case .invalidInput: "Usage error, invalid input, or confirmation required"
    case .notFoundOrConflict: "Resource not found, stale state, conflict, or too late to cancel"
    case .authOrAccess:
      "CLI access disabled, licence required, Google account issue, or password required"
    case .unavailable: "DirBuff app not running, busy, incompatible, sandbox-blocked, or timed out"
    }
  }
}

/// Typed error codes returned on stderr JSON and over IPC.
public enum CLIErrorCode: String, Codable, Sendable, CaseIterable {
  // Usage & validation (exit 2)
  case invalidArguments = "invalid_arguments"
  case unknownCommand = "unknown_command"
  case unknownParameter = "unknown_parameter"
  case validationError = "validation_error"
  case confirmationRequired = "confirmation_required"
  case protectedFolder = "protected_folder"
  case notADirectory = "not_a_directory"
  case folderInBin = "folder_in_bin"

  // Not found / state conflict (exit 3)
  case notFound = "not_found"
  case folderNotFound = "folder_not_found"
  case buffNotWorn = "buff_not_worn"
  case jobNotFound = "job_not_found"
  case conflict = "conflict"
  case invalidState = "invalid_state"
  case staleReceipt = "stale_receipt"
  case tooLate = "too_late"

  // Auth / access / licence (exit 4)
  case cliDisabled = "cli_disabled"
  case licenceRequired = "licence_required"
  case accountRequired = "account_required"
  case wrongAccount = "wrong_account"
  case passwordRequired = "password_required"
  case passwordInvalid = "password_invalid"
  case permissionRequired = "permission_required"

  // App / IPC / environment unavailable (exit 5)
  case appNotRunning = "app_not_running"
  case appUpgradeRequired = "app_upgrade_required"
  case ipcBlocked = "ipc_blocked"
  case ipcUnavailable = "ipc_unavailable"
  case appBusy = "app_busy"
  case starting = "starting"
  case protocolMismatch = "protocol_mismatch"
  case timeout = "timeout"
  case noGUISession = "no_gui_session"

  // Operational / runtime (exit 1)
  case operationFailed = "operation_failed"
  case driveError = "drive_error"
  case resticError = "restic_error"
  case cancelled = "cancelled"
  case internalError = "internal_error"

  public var exitCode: CLIExitCode {
    switch self {
    case .invalidArguments, .unknownCommand, .unknownParameter, .validationError,
      .confirmationRequired, .protectedFolder, .notADirectory, .folderInBin:
      .invalidInput
    case .notFound, .folderNotFound, .buffNotWorn, .jobNotFound, .conflict, .invalidState,
      .staleReceipt, .tooLate:
      .notFoundOrConflict
    case .cliDisabled, .licenceRequired, .accountRequired, .wrongAccount, .passwordRequired,
      .passwordInvalid, .permissionRequired:
      .authOrAccess
    case .appNotRunning, .appUpgradeRequired, .ipcBlocked, .ipcUnavailable, .appBusy, .starting,
      .protocolMismatch, .timeout, .noGUISession:
      .unavailable
    case .operationFailed, .driveError, .resticError, .cancelled, .internalError:
      .failed
    }
  }
}

/// Strictly typed JSON value used for command parameters, responses, and schema manifests.
public enum JSONValue: Sendable, Equatable, Hashable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  public var stringValue: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  public var boolValue: Bool? {
    if case .bool(let value) = self { return value }
    return nil
  }

  public var intValue: Int64? {
    if case .int(let value) = self { return value }
    return nil
  }

  public var doubleValue: Double? {
    switch self {
    case .double(let value): value
    case .int(let value): Double(value)
    default: nil
    }
  }

  public var arrayValue: [JSONValue]? {
    if case .array(let value) = self { return value }
    return nil
  }

  public var objectValue: [String: JSONValue]? {
    if case .object(let value) = self { return value }
    return nil
  }

  public subscript(key: String) -> JSONValue? {
    if case .object(let dict) = self { return dict[key] }
    return nil
  }

  public static func from<T: Encodable>(_ encodable: T) throws -> JSONValue {
    let data = try CLICoding.encoder(pretty: false).encode(encodable)
    return try CLICoding.decoder().decode(JSONValue.self, from: data)
  }
}

extension JSONValue: Codable {
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let bool = try? container.decode(Bool.self) {
      self = .bool(bool)
    } else if let int = try? container.decode(Int64.self) {
      self = .int(int)
    } else if let double = try? container.decode(Double.self) {
      self = .double(double)
    } else if let string = try? container.decode(String.self) {
      self = .string(string)
    } else if let array = try? container.decode([JSONValue].self) {
      self = .array(array)
    } else if let object = try? container.decode([String: JSONValue].self) {
      self = .object(object)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Unsupported JSON value")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}

/// Credentials transmitted out-of-band from `params` so they are never mixed into generic JSON
/// arguments, logged, or persisted in job records.
public struct CLISecrets: Codable, Sendable, Equatable {
  public var password: String?
  public var licenceKey: String?

  public init(password: String? = nil, licenceKey: String? = nil) {
    self.password = password
    self.licenceKey = licenceKey
  }

  public var isEmpty: Bool { password == nil && licenceKey == nil }
}

/// One CLI request sent over the Unix domain socket.
public struct CLIRequest: Codable, Sendable, Equatable {
  public var protocolVersion: Int
  public var command: String
  public var params: [String: JSONValue]
  public var secrets: CLISecrets?
  public var requestID: String?
  public var confirmToken: String?
  public var waitSeconds: Double?

  public init(
    protocolVersion: Int = CLIProtocol.version,
    command: String,
    params: [String: JSONValue] = [:],
    secrets: CLISecrets? = nil,
    requestID: String? = nil,
    confirmToken: String? = nil,
    waitSeconds: Double? = nil
  ) {
    self.protocolVersion = protocolVersion
    self.command = command
    self.params = params
    self.secrets = secrets
    self.requestID = requestID
    self.confirmToken = confirmToken
    self.waitSeconds = waitSeconds
  }
}

/// Structured error returned over IPC and printed to stderr.
public struct CLIErrorPayload: Error, Codable, Sendable, Equatable {
  public var code: CLIErrorCode
  public var message: String
  public var hint: String?
  public var consequences: [String]?
  public var confirmToken: String?
  public var next: [String]?
  public var details: [String: JSONValue]?

  public init(
    code: CLIErrorCode,
    message: String,
    hint: String? = nil,
    consequences: [String]? = nil,
    confirmToken: String? = nil,
    next: [String]? = nil,
    details: [String: JSONValue]? = nil
  ) {
    self.code = code
    self.message = message
    self.hint = hint
    self.consequences = consequences
    self.confirmToken = confirmToken
    self.next = next
    self.details = details
  }

  public var exitCode: CLIExitCode { code.exitCode }
}

/// One CLI response returned over the Unix domain socket.
public struct CLIResponse: Codable, Sendable, Equatable {
  public var protocolVersion: Int
  public var appVersion: String?
  public var ok: Bool
  public var data: JSONValue?
  public var error: CLIErrorPayload?

  public static func success(_ data: JSONValue, appVersion: String? = nil) -> CLIResponse {
    CLIResponse(
      protocolVersion: CLIProtocol.version, appVersion: appVersion, ok: true, data: data,
      error: nil)
  }

  public static func failure(_ error: CLIErrorPayload, appVersion: String? = nil) -> CLIResponse {
    CLIResponse(
      protocolVersion: CLIProtocol.version, appVersion: appVersion, ok: false, data: nil,
      error: error)
  }
}

/// Deterministic JSON encoding/decoding: sorted keys, ISO 8601 UTC dates, unescaped slashes.
public enum CLICoding {
  public static func encoder(pretty: Bool = false) -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting =
      pretty
      ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
      : [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  public static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  public static func encodeString<T: Encodable>(_ value: T, pretty: Bool = false) throws -> String {
    let data = try encoder(pretty: pretty).encode(value)
    return String(decoding: data, as: UTF8.self)
  }

  public static func iso8601(_ date: Date) -> String {
    date.formatted(.iso8601)
  }
}

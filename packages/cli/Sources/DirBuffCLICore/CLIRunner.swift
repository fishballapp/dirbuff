import Foundation

/// Parsed invocation ready for offline execution or IPC dispatch.
public struct ParsedInvocation: Sendable, Equatable {
  public var spec: CommandSpec
  public var params: [String: JSONValue]
  public var secrets: CLISecrets?
  public var confirmToken: String?
  public var waitSeconds: Double?
  public var requestID: String?
  public var socketPathOverride: String?
  public var isPretty: Bool
}

/// Parses raw CLI arguments against `CommandRegistry`, strictly rejecting unknown flags, unknown
/// `--input-file` keys, repeated scalar flags, mixed flag + `--input-file` params, secrets in
/// `--input-file`, and stdin collisions.
public enum CLIParser {
  public enum Outcome: Sendable, Equatable {
    case help(String)
    case invocation(ParsedInvocation)
  }

  public static func parse(
    arguments: [String],
    homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
    currentDirectory: String = FileManager.default.currentDirectoryPath,
    readStdin: () throws -> String = { readStandardInput() },
    readFile: (String) throws -> String = { try String(contentsOfFile: $0, encoding: .utf8) }
  ) throws -> Outcome {
    var tokens = arguments
    var isPretty = false
    var socketPathOverride: String?
    var inputFile: String?
    var confirmToken: String?
    var waitSeconds: Double?
    var requestID: String?
    var passwordStdin = false
    var passwordFile: String?
    var keyStdin = false
    var keyFile: String?
    var wantsHelp = false

    // Extract global flags that may appear anywhere before `--`.
    var remaining: [String] = []
    var index = 0
    var seenDoubleDash = false
    while index < tokens.count {
      let token = tokens[index]
      if seenDoubleDash {
        remaining.append(token)
        index += 1
        continue
      }
      if token == "--" {
        seenDoubleDash = true
        remaining.append(token)
        index += 1
        continue
      }
      switch token {
      case "-h", "--help":
        wantsHelp = true
        index += 1
      case "--pretty":
        isPretty = true
        index += 1
      case "--socket":
        socketPathOverride = try requireScalarValue(
          for: token, existing: socketPathOverride, tokens: tokens, index: &index)
      case "--input-file":
        inputFile = try requireScalarValue(
          for: token, existing: inputFile, tokens: tokens, index: &index)
      case "--confirm":
        confirmToken = try requireScalarValue(
          for: token, existing: confirmToken, tokens: tokens, index: &index)
      case "--wait":
        let raw = try requireScalarValue(
          for: token, existing: waitSeconds.map { String($0) }, tokens: tokens, index: &index)
        guard let parsed = Double(raw), parsed.isFinite, parsed >= 0,
          parsed <= CLIProtocol.maxWaitSeconds
        else {
          throw CLIErrorPayload(
            code: .invalidArguments,
            message:
              "Invalid value '\(raw)' for --wait (expected 0...\(Int(CLIProtocol.maxWaitSeconds)))."
          )
        }
        waitSeconds = parsed
      case "--request-id":
        requestID = try requireScalarValue(
          for: token, existing: requestID, tokens: tokens, index: &index)
      case "--password-stdin":
        if passwordStdin {
          throw CLIErrorPayload(
            code: .invalidArguments, message: "Option --password-stdin may only be passed once.")
        }
        passwordStdin = true
        index += 1
      case "--password-file":
        passwordFile = try requireScalarValue(
          for: token, existing: passwordFile, tokens: tokens, index: &index)
      case "--key-stdin":
        if keyStdin {
          throw CLIErrorPayload(
            code: .invalidArguments, message: "Option --key-stdin may only be passed once.")
        }
        keyStdin = true
        index += 1
      case "--key-file":
        keyFile = try requireScalarValue(
          for: token, existing: keyFile, tokens: tokens, index: &index)
      case "--password", "--key":
        throw CLIErrorPayload(
          code: .invalidArguments,
          message:
            "Passing secrets via \(token) on the command line is disallowed (visible in process lists).",
          hint: token == "--password"
            ? "Use --password-stdin or --password-file <path> instead."
            : "Use --key-stdin or --key-file <path> instead.")
      default:
        remaining.append(token)
        index += 1
      }
    }

    tokens = remaining

    if wantsHelp || tokens.isEmpty {
      return .help(formatHelp(for: tokens))
    }
    if tokens.first == "help" {
      return .help(formatHelp(for: Array(tokens.dropFirst())))
    }

    guard let (spec, commandTokens) = CommandRegistry.match(tokens) else {
      let prefix = tokens.prefix(while: { !$0.hasPrefix("-") })
      let groupMatches = CommandRegistry.matching(prefix: Array(prefix))
      if !groupMatches.isEmpty {
        throw CLIErrorPayload(
          code: .unknownCommand,
          message: "Incomplete command '\(prefix.joined(separator: " "))'.",
          hint: "Available subcommands: \(groupMatches.map(\.id).joined(separator: ", ")).")
      }
      throw CLIErrorPayload(
        code: .unknownCommand,
        message: "Unknown command '\(prefix.joined(separator: " "))'.",
        hint: "Run 'dirbuff schema' or 'dirbuff --help' to list all commands.")
    }

    // Validate global flags against command capabilities.
    if confirmToken != nil, !spec.supportsConfirm {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Command '\(spec.id)' does not take --confirm.")
    }
    if let waitSeconds, !spec.isJobCapable && spec.id != "app start" {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message:
          "Command '\(spec.id)' is not job-backed and does not take --wait (got \(waitSeconds)).")
    }

    // Read secrets cleanly and enforce stdin exclusivity.
    if passwordStdin && passwordFile != nil {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Pass either --password-stdin or --password-file, not both.")
    }
    if keyStdin && keyFile != nil {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Pass either --key-stdin or --key-file, not both.")
    }
    if (passwordStdin || keyStdin) && inputFile == "-" {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Cannot read both --input-file - and a secret from stdin.")
    }
    if passwordStdin && keyStdin {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Cannot read both password and licence key from stdin.")
    }

    var secrets = CLISecrets()
    if passwordStdin || passwordFile != nil {
      guard spec.secret == .optionalPassword || spec.secret == .requiredPassword else {
        throw CLIErrorPayload(
          code: .invalidArguments,
          message: "Command '\(spec.id)' does not accept a backup password.")
      }
      let raw =
        try passwordStdin
        ? readStdin()
        : readFile(
          CLIPath.expandLexical(
            passwordFile!, homeDirectory: homeDirectory, currentDirectory: currentDirectory))
      secrets.password = stripSingleTrailingNewline(raw)
    }
    if keyStdin || keyFile != nil {
      guard spec.secret == .requiredLicenceKey else {
        throw CLIErrorPayload(
          code: .invalidArguments,
          message: "Command '\(spec.id)' does not accept a licence key.")
      }
      let raw =
        try keyStdin
        ? readStdin()
        : readFile(
          CLIPath.expandLexical(
            keyFile!, homeDirectory: homeDirectory, currentDirectory: currentDirectory))
      secrets.licenceKey = stripSingleTrailingNewline(raw)
    }
    if spec.secret == .requiredPassword && secrets.password == nil {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message:
          "Command '\(spec.id)' requires a password via --password-stdin or --password-file <path>."
      )
    }
    if spec.secret == .requiredLicenceKey && secrets.licenceKey == nil {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Command '\(spec.id)' requires a licence key via --key-stdin or --key-file <path>."
      )
    }

    // Parse parameters either from `--input-file` OR from command flags/positionals (never mixed).
    let rawParams: [String: JSONValue]
    if let inputFile {
      guard commandTokens.isEmpty else {
        throw CLIErrorPayload(
          code: .invalidArguments,
          message: "Cannot mix --input-file with positional arguments or command flags.")
      }
      let rawText =
        try inputFile == "-"
        ? readStdin()
        : readFile(
          CLIPath.expandLexical(
            inputFile, homeDirectory: homeDirectory, currentDirectory: currentDirectory))
      guard let data = rawText.data(using: .utf8) else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Input file is not valid UTF-8.")
      }
      let decoded: JSONValue
      do {
        decoded = try CLICoding.decoder().decode(JSONValue.self, from: data)
      } catch {
        throw CLIErrorPayload(
          code: .invalidArguments,
          message: "Invalid JSON in --input-file: \(error.localizedDescription)")
      }
      guard case .object(let dict) = decoded else {
        throw CLIErrorPayload(
          code: .invalidArguments,
          message: "JSON in --input-file must be a top-level object.")
      }
      for secretKey in ["password", "licenceKey", "licenseKey", "key", "secrets"] {
        if dict[secretKey] != nil {
          throw CLIErrorPayload(
            code: .invalidArguments,
            message: "Secrets ('\(secretKey)') are disallowed inside --input-file.",
            hint: "Pass secrets via --password-stdin/--password-file or --key-stdin/--key-file.")
        }
      }
      rawParams = dict
    } else {
      rawParams = try parseCommandTokens(commandTokens, spec: spec)
    }

    // Single strict validation & normalization path for both flags and `--input-file`.
    let validated = try validateAndNormalize(
      params: rawParams, spec: spec, homeDirectory: homeDirectory,
      currentDirectory: currentDirectory)

    // `app start --wait` maps into params["waitSeconds"]; job-backed `--wait` goes onto request.
    var finalParams = validated
    var finalWait = waitSeconds
    if spec.id == "app start", let wait = waitSeconds {
      if finalParams["waitSeconds"] != nil {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Option --wait may only be passed once.")
      }
      finalParams["waitSeconds"] = .double(wait)
      finalWait = nil
    }

    return .invocation(
      ParsedInvocation(
        spec: spec,
        params: finalParams,
        secrets: secrets.isEmpty ? nil : secrets,
        confirmToken: confirmToken,
        waitSeconds: finalWait,
        requestID: requestID,
        socketPathOverride: socketPathOverride,
        isPretty: isPretty))
  }

  private static func requireScalarValue(
    for flag: String, existing: String?, tokens: [String], index: inout Int
  ) throws -> String {
    if existing != nil {
      throw CLIErrorPayload(
        code: .invalidArguments, message: "Option \(flag) may only be passed once.")
    }
    guard index + 1 < tokens.count else {
      throw CLIErrorPayload(
        code: .invalidArguments, message: "Option \(flag) requires a value.")
    }
    let value = tokens[index + 1]
    index += 2
    return value
  }

  private static func parseCommandTokens(_ tokens: [String], spec: CommandSpec) throws
    -> [String: JSONValue]
  {
    let optionsByFlag = Dictionary(uniqueKeysWithValues: spec.options.map { ("--\($0.flag)", $0) })
    var params: [String: JSONValue] = [:]
    var positionals: [String] = []
    var index = 0
    var stopOptions = false

    while index < tokens.count {
      let token = tokens[index]
      if !stopOptions && token == "--" {
        stopOptions = true
        index += 1
        continue
      }
      if !stopOptions && token.hasPrefix("--") {
        let (flagName, inlineValue): (String, String?) = {
          if let eq = token.firstIndex(of: "=") {
            return (String(token[..<eq]), String(token[token.index(after: eq)...]))
          }
          return (token, nil)
        }()
        guard let option = optionsByFlag[flagName] else {
          throw CLIErrorPayload(
            code: .unknownParameter,
            message: "Unknown option '\(flagName)' for command '\(spec.id)'.",
            hint: "Run 'dirbuff \(spec.id) --help' or 'dirbuff schema \(spec.id)'.")
        }
        switch option.kind {
        case .bool:
          if params[option.paramKey] != nil {
            throw CLIErrorPayload(
              code: .invalidArguments,
              message: "Option \(flagName) may only be passed once.")
          }
          if let inlineValue {
            params[option.paramKey] = .bool(try parseBool(inlineValue, flag: flagName))
            index += 1
          } else if index + 1 < tokens.count,
            let nextBool = parseOptionalBool(tokens[index + 1])
          {
            params[option.paramKey] = .bool(nextBool)
            index += 2
          } else {
            params[option.paramKey] = .bool(true)
            index += 1
          }
        case .string, .int, .double:
          if params[option.paramKey] != nil {
            throw CLIErrorPayload(
              code: .invalidArguments,
              message: "Option \(flagName) may only be passed once.")
          }
          let rawValue = try consumeOptionValue(
            flagName, inlineValue: inlineValue, tokens: tokens, index: &index)
          params[option.paramKey] = try parseScalar(rawValue, kind: option.kind, name: flagName)
        case .stringArray:
          let rawValue = try consumeOptionValue(
            flagName, inlineValue: inlineValue, tokens: tokens, index: &index)
          var array = params[option.paramKey]?.arrayValue ?? []
          array.append(.string(rawValue))
          params[option.paramKey] = .array(array)
        case .intArray:
          let rawValue = try consumeOptionValue(
            flagName, inlineValue: inlineValue, tokens: tokens, index: &index)
          let parsed = try parseInt(rawValue, name: flagName)
          var array = params[option.paramKey]?.arrayValue ?? []
          array.append(.int(parsed))
          params[option.paramKey] = .array(array)
        }
      } else if !stopOptions && token.hasPrefix("-") && token != "-" {
        throw CLIErrorPayload(
          code: .unknownParameter,
          message: "Unknown short flag '\(token)' for command '\(spec.id)'.",
          hint:
            "Use '--' before positional values starting with '-', or run 'dirbuff \(spec.id) --help'."
        )
      } else {
        positionals.append(token)
        index += 1
      }
    }

    // Bind positionals to declared arguments.
    var posIndex = 0
    for arg in spec.arguments {
      if arg.kind == .stringArray {
        let rest = Array(positionals.dropFirst(posIndex))
        if !rest.isEmpty {
          params[arg.paramKey] = .array(rest.map(JSONValue.string))
        }
        posIndex = positionals.count
        break
      }
      if posIndex < positionals.count {
        let value = positionals[posIndex]
        posIndex += 1
        params[arg.paramKey] = try parseScalar(value, kind: arg.kind, name: arg.name)
      }
    }
    if posIndex < positionals.count {
      let extra = positionals.dropFirst(posIndex).joined(separator: " ")
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Unexpected positional argument(s) '\(extra)' for command '\(spec.id)'.")
    }

    return params
  }

  private static func consumeOptionValue(
    _ flag: String, inlineValue: String?, tokens: [String], index: inout Int
  ) throws -> String {
    if let inlineValue {
      index += 1
      return inlineValue
    }
    guard index + 1 < tokens.count else {
      throw CLIErrorPayload(
        code: .invalidArguments, message: "Option \(flag) requires a value.")
    }
    let value = tokens[index + 1]
    index += 2
    return value
  }

  private static func parseScalar(_ raw: String, kind: ParamKind, name: String) throws -> JSONValue
  {
    switch kind {
    case .string: return .string(raw)
    case .int: return .int(try parseInt(raw, name: name))
    case .double:
      guard let value = Double(raw), value.isFinite else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Expected a number for \(name), got '\(raw)'.")
      }
      return .double(value)
    case .bool: return .bool(try parseBool(raw, flag: name))
    case .stringArray: return .array([.string(raw)])
    case .intArray: return .array([.int(try parseInt(raw, name: name))])
    }
  }

  private static func parseInt(_ raw: String, name: String) throws -> Int64 {
    guard let value = Int64(raw) else {
      throw CLIErrorPayload(
        code: .invalidArguments, message: "Expected an integer for \(name), got '\(raw)'.")
    }
    return value
  }

  private static func parseBool(_ raw: String, flag: String) throws -> Bool {
    guard let parsed = parseOptionalBool(raw) else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Expected 'true' or 'false' for \(flag), got '\(raw)'.")
    }
    return parsed
  }

  private static func parseOptionalBool(_ raw: String) -> Bool? {
    switch raw.lowercased() {
    case "true": true
    case "false": false
    default: nil
    }
  }

  /// Validates every key, type, required field, allowed enum value, and applies lexical path
  /// expansion. Identical for flag-derived params and `--input-file` params.
  public static func validateAndNormalize(
    params: [String: JSONValue],
    spec: CommandSpec,
    homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) throws -> [String: JSONValue] {
    let allowed = spec.allowedParamKeys
    for key in params.keys.sorted() where !allowed.contains(key) {
      throw CLIErrorPayload(
        code: .unknownParameter,
        message: "Unknown parameter '\(key)' for command '\(spec.id)'.",
        hint: "Allowed parameters: \(allowed.sorted().joined(separator: ", ")).")
    }

    var result: [String: JSONValue] = [:]

    func process(
      key: String, label: String, kind: ParamKind, isRequired: Bool,
      normalization: PathNormalization, allowedValues: [String]?
    ) throws {
      guard let raw = params[key] else {
        if isRequired {
          throw CLIErrorPayload(
            code: .invalidArguments,
            message: "Missing required parameter '\(label)' for command '\(spec.id)'.")
        }
        return
      }
      let checked = try validateType(raw, kind: kind, label: label)
      let normalized = try normalizePaths(
        checked, mode: normalization, label: label, homeDirectory: homeDirectory,
        currentDirectory: currentDirectory)
      if let allowedValues {
        try validateEnum(normalized, allowed: allowedValues, label: label)
      }
      result[key] = normalized
    }

    for arg in spec.arguments {
      try process(
        key: arg.paramKey, label: arg.name, kind: arg.kind, isRequired: arg.isRequired,
        normalization: arg.pathNormalization, allowedValues: arg.allowedValues)
    }
    for opt in spec.options {
      try process(
        key: opt.paramKey, label: "--\(opt.flag)", kind: opt.kind, isRequired: opt.isRequired,
        normalization: opt.pathNormalization, allowedValues: opt.allowedValues)
    }
    return result
  }

  private static func validateType(_ value: JSONValue, kind: ParamKind, label: String) throws
    -> JSONValue
  {
    switch kind {
    case .string:
      guard case .string = value else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Parameter '\(label)' must be a string.")
      }
      return value
    case .int:
      guard case .int = value else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Parameter '\(label)' must be an integer.")
      }
      return value
    case .double:
      if case .double = value { return value }
      if case .int(let intVal) = value { return .double(Double(intVal)) }
      throw CLIErrorPayload(
        code: .invalidArguments, message: "Parameter '\(label)' must be a number.")
    case .bool:
      guard case .bool = value else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Parameter '\(label)' must be a boolean.")
      }
      return value
    case .stringArray:
      guard case .array(let items) = value, items.allSatisfy({ $0.stringValue != nil }) else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Parameter '\(label)' must be an array of strings.")
      }
      return value
    case .intArray:
      guard case .array(let items) = value, items.allSatisfy({ $0.intValue != nil }) else {
        throw CLIErrorPayload(
          code: .invalidArguments, message: "Parameter '\(label)' must be an array of integers.")
      }
      return value
    }
  }

  private static func validateEnum(_ value: JSONValue, allowed: [String], label: String) throws {
    switch value {
    case .string(let s):
      guard allowed.contains(s) else {
        throw CLIErrorPayload(
          code: .validationError,
          message:
            "Invalid value '\(s)' for '\(label)'. Expected one of: \(allowed.joined(separator: ", "))."
        )
      }
    case .array(let items):
      for item in items {
        try validateEnum(item, allowed: allowed, label: label)
      }
    default:
      break
    }
  }

  private static func normalizePaths(
    _ value: JSONValue, mode: PathNormalization, label: String, homeDirectory: String,
    currentDirectory: String
  ) throws -> JSONValue {
    func transform(_ s: String) throws -> String {
      switch mode {
      case .none:
        return s
      case .localPath:
        guard !s.isEmpty else {
          throw CLIErrorPayload(
            code: .validationError, message: "Parameter '\(label)' cannot be an empty path.")
        }
        return CLIPath.expandLexical(
          s, homeDirectory: homeDirectory, currentDirectory: currentDirectory)
      case .folderReference:
        guard !s.isEmpty else {
          throw CLIErrorPayload(
            code: .validationError,
            message: "Parameter '\(label)' cannot be an empty folder reference.")
        }
        if s.allSatisfy(\.isNumber) {
          return s
        }
        return CLIPath.expandLexical(
          s, homeDirectory: homeDirectory, currentDirectory: currentDirectory)
      case .optionalLocalOrRelativePath:
        guard !s.isEmpty else {
          throw CLIErrorPayload(
            code: .validationError, message: "Parameter '\(label)' cannot be an empty path.")
        }
        if s == "~" || s.hasPrefix("~/") || s.hasPrefix("/") {
          return CLIPath.expandLexical(
            s, homeDirectory: homeDirectory, currentDirectory: currentDirectory)
        }
        return s
      }
    }
    switch value {
    case .string(let s): return .string(try transform(s))
    case .array(let items):
      return .array(
        try items.map {
          try normalizePaths(
            $0, mode: mode, label: label, homeDirectory: homeDirectory,
            currentDirectory: currentDirectory)
        })
    default: return value
    }
  }

  private static func stripSingleTrailingNewline(_ text: String) -> String {
    var scalars = text.unicodeScalars
    if scalars.last == "\n" {
      scalars.removeLast()
      if scalars.last == "\r" {
        scalars.removeLast()
      }
    } else if scalars.last == "\r" {
      scalars.removeLast()
    }
    return String(scalars)
  }

  public static func readStandardInput() -> String {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    return String(decoding: data, as: UTF8.self)
  }

  // MARK: --help formatter

  public static func formatHelp(for tokens: [String]) -> String {
    let clean = tokens.filter { !$0.hasPrefix("-") }
    if let (spec, _) = CommandRegistry.match(clean), spec.path == clean {
      var lines: [String] = []
      let argUsage = spec.arguments.map { $0.isRequired ? "<\($0.name)>" : "[\($0.name)]" }
        .joined(separator: " ")
      lines.append("Usage: dirbuff \(spec.id)\(argUsage.isEmpty ? "" : " " + argUsage) [options]")
      lines.append("")
      lines.append(spec.summary)
      if !spec.arguments.isEmpty {
        lines.append("")
        lines.append("Arguments:")
        for arg in spec.arguments {
          lines.append(
            "  \(arg.name.padding(toLength: 18, withPad: " ", startingAt: 0)) \(arg.description)")
        }
      }
      if !spec.options.isEmpty {
        lines.append("")
        lines.append("Options:")
        for opt in spec.options {
          let label = "--\(opt.flag)\(opt.kind == .bool ? "" : " <\(opt.kind.rawValue)>")"
          lines.append(
            "  \(label.padding(toLength: 26, withPad: " ", startingAt: 0)) \(opt.description)")
        }
      }
      if spec.secret != .none || spec.supportsConfirm || spec.isJobCapable {
        lines.append("")
        lines.append("Contract:")
        if spec.secret == .requiredPassword || spec.secret == .optionalPassword {
          lines.append(
            "  Secret input: --password-stdin or --password-file <path> (\(spec.secret == .requiredPassword ? "required" : "optional"))"
          )
        }
        if spec.secret == .requiredLicenceKey {
          lines.append("  Secret input: --key-stdin or --key-file <path> (required)")
        }
        if spec.supportsConfirm {
          lines.append(
            "  Confirmation: first call returns confirmation_required + token; re-run with --confirm <token>"
          )
        }
        if spec.isJobCapable {
          lines.append(
            "  Job-capable: supports --wait <seconds> and --request-id <id>; track with 'dirbuff job get|wait|cancel'"
          )
        }
      }
      if !spec.examples.isEmpty {
        lines.append("")
        lines.append("Examples:")
        for example in spec.examples {
          lines.append("  \(example.joined(separator: " "))")
        }
      }
      return lines.joined(separator: "\n")
    }

    let matching = CommandRegistry.matching(prefix: clean)
    var lines = [
      "dirbuff — agent-first CLI for DirBuff (JSON on stdout, JSON errors on stderr)",
      "",
      "Discovery: 'dirbuff schema [command...]' | 'dirbuff guide'",
      "Global options: --pretty, --socket <path>, --input-file <path|->, --confirm <token>, --wait <sec>, --request-id <id>",
      "",
      clean.isEmpty ? "Commands:" : "Commands under '\(clean.joined(separator: " "))':",
    ]
    for cmd in matching {
      lines.append("  \(cmd.id.padding(toLength: 30, withPad: " ", startingAt: 0)) \(cmd.summary)")
    }
    return lines.joined(separator: "\n")
  }
}

/// Top-level CLI runner used by the `dirbuff` executable and end-to-end tests.
public enum CLIRunner {
  public struct Output: Sendable, Equatable {
    public var exitCode: CLIExitCode
    public var stdout: String
    public var stderr: String

    public init(exitCode: CLIExitCode, stdout: String = "", stderr: String = "") {
      self.exitCode = exitCode
      self.stdout = stdout
      self.stderr = stderr
    }
  }

  public static func run(
    arguments: [String],
    transportFactory: (@Sendable (String) -> any CLITransport)? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
    currentDirectory: String = FileManager.default.currentDirectoryPath,
    readStdin: () throws -> String = {
      let data = FileHandle.standardInput.readDataToEndOfFile()
      return String(decoding: data, as: UTF8.self)
    },
    readFile: (String) throws -> String = { try String(contentsOfFile: $0, encoding: .utf8) }
  ) async -> Output {
    do {
      let parsed = try CLIParser.parse(
        arguments: arguments,
        homeDirectory: homeDirectory,
        currentDirectory: currentDirectory,
        readStdin: readStdin,
        readFile: readFile)

      switch parsed {
      case .help(let text):
        return Output(exitCode: .ok, stdout: text + "\n")

      case .invocation(let invocation):
        let socketPath = try CLISocketPath.resolve(
          explicit: invocation.socketPathOverride, environment: environment)

        if invocation.spec.mode == .offline {
          let data = try await OfflineCommands.run(
            invocation.spec, params: invocation.params, socketPath: socketPath,
            environment: environment)
          let json = try CLICoding.encodeString(data, pretty: invocation.isPretty)
          return Output(exitCode: .ok, stdout: json + "\n")
        }

        let transport = transportFactory?(socketPath) ?? CLISocketClient(socketPath: socketPath)
        let request = CLIRequest(
          command: invocation.spec.id,
          params: invocation.params,
          secrets: invocation.secrets,
          requestID: invocation.requestID,
          confirmToken: invocation.confirmToken,
          waitSeconds: invocation.waitSeconds)

        let ipcTimeout = computeSocketTimeout(for: invocation)
        let response = try await transport.send(request, timeoutSeconds: ipcTimeout)

        if response.ok, let data = response.data {
          let json = try CLICoding.encodeString(data, pretty: invocation.isPretty)
          return Output(exitCode: .ok, stdout: json + "\n")
        }
        let errorPayload =
          response.error
          ?? CLIErrorPayload(
            code: .internalError, message: "DirBuff returned an empty error response.")
        return formatError(errorPayload, pretty: invocation.isPretty)
      }
    } catch let error as CLIErrorPayload {
      return formatError(error, pretty: arguments.contains("--pretty"))
    } catch {
      return formatError(
        CLIErrorPayload(code: .operationFailed, message: error.localizedDescription),
        pretty: arguments.contains("--pretty"))
    }
  }

  private static func computeSocketTimeout(for invocation: ParsedInvocation) -> Double {
    if invocation.spec.id == "job wait" {
      let wait =
        invocation.params["timeoutSeconds"]?.doubleValue ?? CLIProtocol.defaultJobWaitSeconds
      return max(15, wait + 15)
    }
    if invocation.spec.isJobCapable {
      let wait = invocation.waitSeconds ?? CLIProtocol.defaultWaitSeconds
      return max(15, wait + 15)
    }
    return 30
  }

  private static func formatError(_ error: CLIErrorPayload, pretty: Bool) -> Output {
    let encoded =
      (try? CLICoding.encodeString(error, pretty: pretty))
      ?? "{\"code\":\"internal_error\",\"message\":\"Failed to encode error\"}"
    return Output(exitCode: error.exitCode, stderr: encoded + "\n")
  }

  /// Process entrypoint called by the `dirbuff` executable.
  public static func main() async -> Never {
    let output = await run(arguments: Array(CommandLine.arguments.dropFirst()))
    if !output.stdout.isEmpty {
      FileHandle.standardOutput.write(Data(output.stdout.utf8))
    }
    if !output.stderr.isEmpty {
      FileHandle.standardError.write(Data(output.stderr.utf8))
    }
    exit(output.exitCode.rawValue)
  }
}

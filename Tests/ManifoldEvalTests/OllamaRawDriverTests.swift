import XCTest

@testable import ManifoldEval

/// Unit tests for the Ollama wire-encoding built by
/// ``OllamaRawDriver/makeOptions(from:)`` — the pure builder extracted from
/// `run(model:prompt:sampler:repeatIndex:)` so the always-explicit encoding is
/// testable without a live Ollama or a mocked `URLSession`.
///
/// These pin down two honesty bugs fixed alongside the `diff` triage fix:
///   1. `top_k` must never be omitted from the request body — omitting it is
///      NOT equivalent to sending `0` (verified live against Ollama 0.30.11:
///      omitted falls back to Ollama's own undocumented default, ~40; explicit
///      `0` genuinely disables top-k).
///   2. `stop` must always be sent as an explicit empty array — `raw: true`
///      does not bypass a model-baked `PARAMETER stop` (verified live: a model
///      with `PARAMETER stop "France"` truncated a raw generation to a single
///      token; `stop: []` neutralises it).
final class OllamaRawDriverTests: XCTestCase {

  private func encodedJSON(_ options: OllamaRawDriver.GenerateRequest.Options) throws -> [String:
    Any]
  {
    let data = try JSONEncoder().encode(options)
    let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    return object
  }

  // MARK: - Only terminal responses become measurements

  func testCompletedResponsePreservesMeasuredText() throws {
    let response = try OllamaRawDriver.completedResponse(
      from: Data(#"{"response":"4", "done":true}"#.utf8))
    XCTAssertEqual(response.response, "4")
  }

  func testIncompleteResponseCannotBecomeAMeasurement() {
    // Removing the production completion guard makes this assertion fail.
    XCTAssertThrowsError(
      try OllamaRawDriver.completedResponse(
        from: Data(#"{"response":"4", "done":false}"#.utf8))
    ) { error in
      XCTAssertEqual(
        error as? DifferentialError,
        .ollamaRequestFailed(
          reason: "generation did not finish (done=false); no regression score was measured"))
    }
  }

  func testMissingOrMalformedCompletionMarkerCannotBecomeAMeasurement() {
    for body in [#"{"response":"4"}"#, #"{"response":"4", "done":"true"}"#, "not JSON"] {
      XCTAssertThrowsError(try OllamaRawDriver.completedResponse(from: Data(body.utf8))) { error in
        guard case DifferentialError.ollamaDecodeFailed = error else {
          return XCTFail("expected a decode failure, got \(error)")
        }
      }
    }
  }

  func testTerminalEmptyTextIsNotInventedOrReplaced() throws {
    // Empty measured model output remains distinct from an incomplete response;
    // stricter live controls separately require nonempty output before scoring.
    let response = try OllamaRawDriver.completedResponse(
      from: Data(#"{"response":"", "done":true}"#.utf8))
    XCTAssertEqual(response.response, "")
  }

  // Exercise the actual session boundary as well as the pure decoder. Each
  // session owns a stateless fixture protocol and a unique hostname.
  private func fixtureRun(_ scenario: String) async throws -> RawRun {
    let url = try XCTUnwrap(
      URL(string: "http://\(scenario).\(UUID().uuidString).ollama-raw.test"))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RawResponseFixtureProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    return try await OllamaRawDriver(baseURL: url, session: session).run(
      model: "fixture:exact", prompt: "2 + 2 =", sampler: .greedy, repeatIndex: 0)
  }

  func testRunRejectsNonHTTPResponse() async {
    do {
      _ = try await fixtureRun("non-http")
      XCTFail("non-HTTP data must not become a measured RawRun")
    } catch {
      XCTAssertEqual(
        error as? DifferentialError,
        .ollamaRequestFailed(reason: "generation returned a non-HTTP response"))
    }
  }

  func testRunRejectsHTTPFailureBeforeDecoding() async {
    do {
      _ = try await fixtureRun("bad-status")
      XCTFail("HTTP failure must not become a measured RawRun")
    } catch {
      XCTAssertEqual(error as? DifferentialError, .ollamaHTTPStatus(code: 503, body: "unavailable"))
    }
  }

  func testRunRejectsIncompleteAndMissingCompletionMarkers() async {
    for scenario in ["incomplete", "missing"] {
      do {
        _ = try await fixtureRun(scenario)
        XCTFail("\(scenario) response must not become a measured RawRun")
      } catch let error as DifferentialError {
        switch (scenario, error) {
        case ("incomplete", .ollamaRequestFailed), ("missing", .ollamaDecodeFailed): break
        default: XCTFail("unexpected boundary failure for \(scenario): \(error)")
        }
      } catch {
        XCTFail("unexpected error: \(error)")
      }
    }
  }

  func testRunPreservesCompleteHTTPMeasurement() async throws {
    let run = try await fixtureRun("complete")
    XCTAssertEqual(run.output, "4")
    XCTAssertEqual(run.model, "fixture:exact")
    XCTAssertEqual(run.promptSha256, PromptHash.sha256Hex(of: "2 + 2 ="))
  }

  func testRunPreservesTerminalEmptyText() async throws {
    let run = try await fixtureRun("empty")
    XCTAssertEqual(run.output, "")
  }

  // MARK: - topK: always explicit, never omitted

  func testTopKIsPresentInWireJSONWhenZero() throws {
    // The concrete bug: SamplerConfig's default is topK == 0. The old code
    // (`sampler.topK > 0 ? sampler.topK : nil`) omitted the key here.
    let options = OllamaRawDriver.makeOptions(from: SamplerConfig(topK: 0))
    let json = try encodedJSON(options)
    XCTAssertNotNil(json["top_k"], "top_k must never be omitted from the wire request, even at 0")
    XCTAssertEqual(json["top_k"] as? Int, 0)
  }

  func testTopKIsPresentInWireJSONWhenPositive() throws {
    let options = OllamaRawDriver.makeOptions(from: SamplerConfig(topK: 40))
    let json = try encodedJSON(options)
    XCTAssertEqual(json["top_k"] as? Int, 40)
  }

  func testMakeOptionsNeverOptionalizesTopK() {
    // Type-level guard: Options.topK is a plain Int (not Int?) so the
    // "omit when <= 0" ternary can never be reintroduced without a
    // compile error at the call site.
    let options = OllamaRawDriver.makeOptions(from: .greedy)
    let topK: Int = options.topK
    XCTAssertEqual(topK, 0)
  }

  // MARK: - stop: always explicit empty

  func testStopIsAlwaysSentAsExplicitEmptyArray() throws {
    let options = OllamaRawDriver.makeOptions(from: .greedy)
    let json = try encodedJSON(options)
    let stop = try XCTUnwrap(json["stop"] as? [String], "stop must be present in the wire request")
    XCTAssertTrue(
      stop.isEmpty, "stop must be explicitly empty so no model-baked PARAMETER stop applies")
  }

  func testStopIsEmptyRegardlessOfSamplerConfig() throws {
    // SamplerConfig has no stop-sequence field — stop:[] is a driver-level
    // decision independent of the sampler the caller requested.
    let options = OllamaRawDriver.makeOptions(
      from: SamplerConfig(temperature: 0.7, seed: 3, topK: 20, repeatPenalty: 1.3, maxTokens: 256)
    )
    XCTAssertEqual(options.stop, [])
  }

  // MARK: - Every other field passes through the sampler untouched

  func testOtherOptionsFieldsPassThroughFromSampler() {
    let sampler = SamplerConfig(
      temperature: 0.5, seed: 7, topK: 12, repeatPenalty: 1.2, maxTokens: 99)
    let options = OllamaRawDriver.makeOptions(from: sampler)
    XCTAssertEqual(options.temperature, 0.5)
    XCTAssertEqual(options.seed, 7)
    XCTAssertEqual(options.topK, 12)
    XCTAssertEqual(options.repeatPenalty, 1.2)
    XCTAssertEqual(options.numPredict, 99)
  }
}

/// No shared mutable stubs: all fixture data comes from the request hostname.
private final class RawResponseFixtureProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host?.hasSuffix(".ollama-raw.test") == true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let scenario = url.host?.split(separator: ".").first else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let body: String
    switch scenario {
    case "bad-status": body = "unavailable"
    case "incomplete": body = #"{"response":"4","done":false}"#
    case "missing": body = #"{"response":"4"}"#
    case "empty": body = #"{"response":"","done":true}"#
    default: body = #"{"response":"4","done":true}"#
    }
    let response: URLResponse
    if scenario == "non-http" {
      response = URLResponse(
        url: url, mimeType: "application/json", expectedContentLength: body.utf8.count,
        textEncodingName: "utf-8")
    } else {
      guard let http = HTTPURLResponse(
        url: url, statusCode: scenario == "bad-status" ? 503 : 200,
        httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
      else {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        return
      }
      response = http
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

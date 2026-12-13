import XCTest

@testable import ManifoldEval

/// Live integration test that verifies ``RegressionGate`` returns the verdict
/// implied by independently scored Ollama outputs, fed directly to the gate via
/// ``OllamaRawDriver`` (the same producer path ``RegressionRunner`` uses).
///
/// This exercises the gate logic on a *different-models* pair whose score
/// difference was observed in the historical verification run. It is a live
/// assertion, not a universal claim about either model. The genuine same-model
/// **cross-quant** verification lives in
/// `RegressionCrossQuantLiveTests`.
///
/// **Env-gated** (`RUN_OLLAMA_LIVE=1`): CI has no Ollama, so these skip there.
/// Run locally with:
///
///     RUN_OLLAMA_LIVE=1 \
///       REGRESSION_GATE_BASELINE_MODEL=llama3.1:8b \
///       REGRESSION_GATE_REDRIVEN_MODEL=gemma3:4b \
///       REGRESSION_GATE_STABLE_MODEL=gemma3:4b \
///       swift test --filter RegressionGateLiveTests
///
/// ## What this proves
///
/// 1. **Gate matches measured scores** (`testConfiguredPairVerdictMatchesMeasuredScores`):
///    In the 2026-06-30 observation, `llama3.1-8b:latest` (baseline) produced
///    output containing "4" for "2 + 2 =" in raw mode (score=1.0), while
///    `gemma3-4b:latest` (re-driven) entered question-listing mode and produced
///    "?\n\nWhat is the capital of France?..." (score=0.0). Current tags may
///    behave differently, so the test independently scores both completed
///    outputs and requires the gate to return that exact measured verdict.
///
/// 2. **No false positive** (`testStablePairProducesNoFalsePositive`):
///    The same configured model runs both legs at temp=0. The assertion requires
///    both measured outputs to receive the same score → `.stable`.
///
/// ## What this does NOT prove
///
/// - Cross-quant parity: this test uses two *different models* as a proxy, so it
///   exercises a live verdict but does not guarantee score movement or prove that
///   the gate tracks a real re-quant. A stable live result leaves the `.moved`
///   branch unexercised; deterministic `RegressionGateTests` retain positive and
///   negative movement coverage. The same-model Q8-vs-Q4 cross-quant case is covered by
///   `RegressionCrossQuantLiveTests`.
///
/// See `docs/P4-VERIFICATION.md` for the full run record and analysis.
final class RegressionGateLiveTests: XCTestCase {

  private var isEnabled: Bool {
    ProcessInfo.processInfo.environment["RUN_OLLAMA_LIVE"] == "1"
  }

  private var configuration: RegressionGateLiveConfiguration {
    get throws {
      try RegressionGateLiveConfiguration(environment: ProcessInfo.processInfo.environment)
    }
  }

  private func ollamaURL() throws -> URL {
    let raw = ProcessInfo.processInfo.environment["OLLAMA_URL"] ?? "http://localhost:11434"
    guard let url = URL(string: raw) else {
      throw RegressionGateLiveConfigurationError.invalidOllamaURL(raw)
    }
    return url
  }

  private func preflightModels(
    _ roles: [(role: String, model: String)],
    at url: URL
  ) async throws {
    let evidence: [OllamaModelEvidence]
    do {
      evidence = try await OllamaModelPreflight.fetch(
        requiredModels: roles.map { $0.model }, baseURL: url)
    } catch let error as OllamaModelPreflightError {
      if case .missingModels = error {
        throw XCTSkip(error.localizedDescription)
      }
      throw error
    }

    let byName = Dictionary(uniqueKeysWithValues: evidence.map { ($0.name, $0) })
    for item in roles {
      let model = try XCTUnwrap(byName[item.model], "preflight must return every requested model")
      print(
        "[regression-gate model] role=\(item.role) name=\(model.name) "
          + "digest=\(model.digest) quant=\(model.quantizationLevel ?? "<unreported>")")
    }
  }

  /// `OllamaRawDriver.run` requires a decoded non-streaming response with `done=true`.
  /// Refuse to score a completed response that contains no visible content.
  private func requireCompletedNonemptyOutput(_ run: RawRun, role: String) -> Bool {
    guard !run.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      XCTFail("\(role) model '\(run.model)' completed with an empty output")
      return false
    }
    return true
  }

  // MARK: - Probe prompt

  /// The prompt fed to both models in raw mode.
  ///
  /// Raw mode (`raw: true` in `OllamaRawDriver`) bypasses Ollama's chat
  /// template — the string is sent directly to the model for completion. This
  /// is the same prompt used in the determinism smoke tests and in the dated
  /// 2026-06-30 observation; current model tags need not reproduce that split.
  private let probe = "2 + 2 ="

  // MARK: - Configured pair test

  /// The gate must return the verdict implied by independently scoring the
  /// configured baseline and re-driven outputs.
  ///
  /// The 2026-06-30 tags produced `.moved(delta: -1.0)`. That is historical
  /// evidence rather than a promise about mutable model tags: current scores
  /// decide which exact branch this live run qualifies.
  func testConfiguredPairVerdictMatchesMeasuredScores() async throws {
    try XCTSkipUnless(isEnabled, "set RUN_OLLAMA_LIVE=1 to run live regression gate tests")

    let liveConfiguration = try configuration
    let url = try ollamaURL()
    try await preflightModels(
      [
        ("baseline", liveConfiguration.baselineModel),
        ("re-driven", liveConfiguration.reDrivenModel),
      ],
      at: url)
    let driver = OllamaRawDriver(baseURL: url, coreCommit: "live-p4-verify")
    let scorer = ContainsRegressionScorer(expected: "4")

    // --- Baseline run (llama3.1-8b) ---
    let baseline = try await driver.run(
      model: liveConfiguration.baselineModel,
      prompt: probe,
      sampler: .greedy,
      repeatIndex: 0
    )
    // --- Re-driven run (gemma3-4b — proxy for a model change) ---
    let reDriven = try await driver.run(
      model: liveConfiguration.reDrivenModel,
      prompt: probe,
      sampler: .greedy,
      repeatIndex: 0
    )

    guard
      requireCompletedNonemptyOutput(baseline, role: "baseline"),
      requireCompletedNonemptyOutput(reDriven, role: "re-driven")
    else { return }

    // Score both outputs independently before asking the gate for its verdict.
    // `baselineScore` models the persisted score supplied by production callers;
    // `reDrivenScore` is the independent oracle for this live assertion.
    let baselineScore = try XCTUnwrap(
      try scorer.score(baseline.output),
      "ContainsRegressionScorer must always score the nonempty baseline output"
    )
    let reDrivenScore = try XCTUnwrap(
      try scorer.score(reDriven.output),
      "ContainsRegressionScorer must always score the nonempty re-driven output"
    )

    // Prompt-hash invariant: same prompt string → same SHA-256. The gate
    // would return .indeterminate if these differ — verify it won't.
    XCTAssertEqual(
      baseline.promptSha256, reDriven.promptSha256,
      "both runs used the same prompt string; SHA-256 must match"
    )

    // --- Gate verdict ---
    let gate = RegressionGate(threshold: 0.05)
    let verdict = try gate.check(
      baseline: baseline,
      baselineScore: baselineScore,
      reDriven: reDriven,
      scorer: scorer
    )
    let expectedDelta = reDrivenScore - baselineScore

    switch verdict {
    case .moved(let delta):
      XCTAssertGreaterThan(
        abs(expectedDelta), gate.threshold,
        "gate returned .moved even though independently measured delta \(expectedDelta) "
          + "does not exceed threshold \(gate.threshold)"
      )
      XCTAssertEqual(
        delta, expectedDelta,
        "gate must preserve the independently measured signed delta exactly")
      print(
        "[regression-gate verdict] baselineScore=\(baselineScore) "
          + "reDrivenScore=\(reDrivenScore) delta=\(expectedDelta) branch=moved")
    case .stable:
      XCTAssertLessThanOrEqual(
        abs(expectedDelta), gate.threshold,
        "gate returned .stable even though independently measured delta \(expectedDelta) "
          + "exceeds threshold \(gate.threshold)"
      )
      print(
        "[regression-gate verdict] baselineScore=\(baselineScore) "
          + "reDrivenScore=\(reDrivenScore) delta=\(expectedDelta) branch=stable; "
          + "live moved branch not exercised")
    case .indeterminate(let reason):
      XCTFail(
        "fully measured nonempty outputs for the same prompt must not be indeterminate: \(reason)")
    }
  }

  // MARK: - Stable pair test

  /// The gate must return `.stable` when the same deterministic model is used
  /// for both the baseline and the re-driven run.
  ///
  /// **Expected verdict:** `.stable`
  /// - Both legs use the exact `REGRESSION_GATE_STABLE_MODEL` tag.
  /// - The live assertion requires both measured outputs to receive the same score.
  /// - Equal scores produce delta 0.0, which is ≤ the 0.05 threshold.
  func testStablePairProducesNoFalsePositive() async throws {
    try XCTSkipUnless(isEnabled, "set RUN_OLLAMA_LIVE=1 to run live regression gate tests")

    let liveConfiguration = try configuration
    let url = try ollamaURL()
    try await preflightModels(
      [
        ("stable-baseline", liveConfiguration.stableModel),
        ("stable-re-driven", liveConfiguration.stableModel),
      ],
      at: url)
    let driver = OllamaRawDriver(baseURL: url, coreCommit: "live-p4-verify")
    let scorer = ContainsRegressionScorer(expected: "4")

    // --- Baseline run ---
    let baseline = try await driver.run(
      model: liveConfiguration.stableModel,
      prompt: probe,
      sampler: .greedy,
      repeatIndex: 0
    )

    // --- Re-driven run (same model, same prompt, repeatIndex 1) ---
    let reDriven = try await driver.run(
      model: liveConfiguration.stableModel,
      prompt: probe,
      sampler: .greedy,
      repeatIndex: 1
    )

    guard
      requireCompletedNonemptyOutput(baseline, role: "stable baseline"),
      requireCompletedNonemptyOutput(reDriven, role: "stable re-driven")
    else { return }

    XCTAssertEqual(
      baseline.model, reDriven.model,
      "stable control must run the same configured model on both legs")
    let baselineScore = try XCTUnwrap(
      try scorer.score(baseline.output),
      "ContainsRegressionScorer must always score the nonempty stable baseline output")
    let reDrivenScore = try XCTUnwrap(
      try scorer.score(reDriven.output),
      "ContainsRegressionScorer must always score the nonempty stable re-driven output")
    XCTAssertEqual(
      reDrivenScore, baselineScore,
      "same configured stable model must receive equal scores on both completed runs")

    let gate = RegressionGate(threshold: 0.05)
    let verdict = try gate.check(
      baseline: baseline,
      baselineScore: baselineScore,
      reDriven: reDriven,
      scorer: scorer
    )

    // sabotage: make the re-driven output score differently from the baseline
    // → |delta|=1.0 > threshold → .moved
    XCTAssertEqual(
      verdict, .stable,
      "same deterministic model must not trip the gate. "
        + "baselineOutput='\(baseline.output.prefix(80))' (score \(baselineScore)) "
        + "reDrivenOutput='\(reDriven.output.prefix(80))'"
    )
    print(
      "[regression-gate verdict] pair=stable-control baselineScore=\(baselineScore) "
        + "reDrivenScore=\(reDrivenScore) delta=\(reDrivenScore - baselineScore) branch=stable")
  }
}

// MARK: - ContainsRegressionScorer

/// Scores a model output `1.0` if it contains `expected`, else `0.0`.
///
/// Designed for the historical "2 + 2 =" observation: the configured baseline
/// included "4" while the configured re-driven model did not. A live run must
/// measure that difference again; the scorer does not assume it universally.
///
/// The binary scoring produces an unambiguous delta of 1.0 between the two
/// models when the observation holds, keeping the delta far from the threshold.
///
/// **Test-only.** Not for production use — a production scorer would live in
/// `Sources/ManifoldEval` with proper documentation and benchmarking.
private struct ContainsRegressionScorer: RegressionScorer {
  let expected: String

  func score(_ output: String) throws -> Double? {
    output.contains(expected) ? 1.0 : 0.0
  }
}

# yap — what I would do differently if I rebuilt it from scratch

If I started from scratch, I would **keep the product and the Swift/macOS stack, but redesign the orchestration around a deterministic, testable caption engine**. The transcription heuristics and measured quality work are too valuable to discard.

The current code already has several excellent decisions:

- Apple for immediate previews, Whisper for accurate finals, and Apple as a fallback.
- Speculative Whisper decoding during pauses.
- Homophone validation for LLM corrections.
- Separate terminal, subtitle, and event-stream sinks.
- Real CER/latency measurements and detailed regression history in `BUG.md`.

A rewrite should preserve those behaviors while making them easier to evolve.

## 1. Build one explicit caption-processing core

Currently, `Sources/yap/WhisperListen.swift:25-428` coordinates audio capture, model loading, VAD, buffering, speculative decoding, filtering, timestamps, translation setup, and shutdown. It works, but too many policies live in one large function with nested functions.

I would separate it into:

```text
AudioSource
    ↓ AsyncStream<AudioFrame>
UtteranceSegmenter
    ↓
RecognitionCoordinator ─── Apple preview
    ↓                    └─ Whisper finals
CaptionReducer
    ↓
Versioned Transcript Session ─── correction / reading / translation workers
    ↓
Terminal · SRT/VTT/JSON · Browser · MCP
```

Each component would have a narrow interface:

- `AudioSource`: produces timestamped frames.
- `VoiceActivityDetector`: classifies frames; it does not own captioning decisions.
- `UtteranceSegmenter`: decides pause confirmation, speculative boundaries, and forced splits.
- `SpeechRecognizing`: common Apple/Whisper hypothesis interface.
- `CaptionReducer`: a pure state machine converting recognition results into transcript revisions.
- `CaptionEnricher`: correction, reading, and translation.
- `CaptionSink`: presentation only.

The most important piece would be the **pure reducer**. Given audio events, recognition hypotheses, and clock advances, it should always produce the same events. That would make pause handling, speculative-result reuse, fallback selection, and late LLM responses reproducible in tests.

## 2. Use a versioned transcript model instead of parallel output paths

`CaptionEvent` (`Sources/yap/CaptionEvents.swift:8-29`) is already a good abstraction, but lines, notes, live text, and cues remain separate representations. I would use a central model such as:

```text
CaptionLine
  stable ID
  revision
  audio time range
  heard text
  corrected text
  reading/ruby
  translation
  word timings
  recognizer/provenance
  confidence and filter decisions
  enrichment state
```

Consumers would receive `upsert(line)` and `delete/replace` events. A late translation would simply increment that line's revision.

This would provide:

- One source of truth for terminal, browser, JSON, and transcript downloads.
- Raw and corrected text always retained with provenance.
- No browser history stored as pre-encoded JSON strings.
- A stable, versioned JSON schema suitable for external consumers.
- Easier implementation of editing, exporting, search, and session persistence.

SRT/VTT would still wait for whatever information their export policy requires; that would be a **sink decision**, not a different caption pipeline.

Batch transcription and live listening could also share this transcript model. They need different decoding schedules, but not different document and export models.

## 3. Make audio time, buffering, and backpressure first-class

I would replace callback-plus-array orchestration with timestamped streams and bounded buffering.

Concrete changes:

- Stream file decoding instead of storing the entire recording in `FileAudioSource.samples` (`Sources/yap/AudioSource.swift:86-87`).
- Decode ffmpeg output incrementally and consume stdout/stderr concurrently.
- Use a bounded ring buffer with absolute sample offsets instead of repeated array front removal.
- Carry capture timestamps on every frame rather than deriving timing from timers and buffer positions.
- Define explicit overload behavior when recognition falls behind: memory cap, disk spill during long model downloads, or a documented degradation strategy.
- Inject a clock so file playback, real-time capture, and tests share scheduling logic without sleeping in real time.

This addresses the known whole-file memory issue (BUG.md R11) and makes behavior under long recordings and slow models predictable.

## 4. Make LLM enrichment completely non-blocking

The combined correction/reading/translation request is a good optimization, and captions already avoid waiting indefinitely for notes (`Sources/yap/CaptionAssembler.swift:38-45`). I would go further:

- Caption text always finalizes independently of enrichment.
- Each enrichment has its own deadline and cancellation behavior.
- Sequential requests are required only where conversational context depends on ordering; independent work can use bounded concurrency.
- Add retries with jitter for transient failures and a circuit breaker for repeated failures.
- Inject an `HTTPClient` protocol instead of calling `URLSession` directly.
- Replace `[String: Any]` request construction and permissive JSON extraction with typed `Codable` models and provider-specific compatibility tests.
- Support generic OpenAI-compatible and local endpoints behind the same provider interface.

I would also add a useful feedback loop: let users approve a correction or reading in the browser and save it to a named vocabulary profile. Session-only learning is helpful; reviewed, persistent terminology would improve subsequent episodes substantially.

## 5. Replace string-based configuration with typed capabilities

The browser currently constructs argument strings and calls `Listen.parse(arguments)` (`Sources/yap/Web.swift:290-303`). I would invert that relationship:

```text
CaptureConfig
EngineConfig
EnrichmentConfig
OutputConfig
```

CLI options, browser settings, and MCP parameters would all map into these typed values. One validator would return engine capabilities and incompatible options.

That would eliminate cases where Whisper accepts but ignores options such as `--fast`, `--censor`, and `--word-timestamps`. Unsupported combinations should either be implemented or rejected clearly.

One `CaptureSession` should also own startup, cancellation, draining, and shutdown. Signal handling and terminal restoration currently have separate implementations across commands; those belong in one lifecycle layer.

Swift concurrency safety should be architectural rather than patched with `@unchecked Sendable` and `nonisolated(unsafe)`. Some unsafe wrappers may remain necessary around Apple frameworks, but they should be confined to narrow adapters, with the core fully `Sendable` and deterministic.

## 6. Turn the existing evaluation work into regression infrastructure

The project's measurements are one of its strongest assets. I would preserve the current unit tests and CER tooling, then add three layers:

1. **Deterministic pipeline tests**
   - Fake clock and scripted audio frames.
   - Fake Apple and Whisper recognizers.
   - Pause arrives, then speech resumes.
   - Speculative result accepted or discarded.
   - Whisper output filtered and Apple fallback selected.
   - LLM response late, failed, cancelled, or out of order.
   - Shutdown during capture, decoding, and model loading.

2. **Recorded trace replay**
   - Save anonymized recognizer hypotheses and timing traces.
   - Replay them through the reducer without real audio or model execution.
   - Every subtle live-caption bug becomes a permanent regression fixture.

3. **Scheduled real-audio benchmarks**
   - Versioned Japanese clips covering dialogue, music, names, short interjections, continuous speech, and noisy recordings.
   - Track CER, deletion rate, reading accuracy, false correction rate, finalization latency, p95/p99 decode time, CPU, and memory.
   - Compare against a reviewed baseline rather than treating CER alone as the objective.

The existing `BUG.md` thresholds and rejected experiments would become executable fixtures and benchmark metadata.

## 7. Improve privacy, setup, and distribution from day one

For a polished release, I would:

- Keep cloud enrichment off by default, especially for `yap web`, and show a persistent indicator whenever text leaves the machine.
- Store API keys in Keychain, with environment variables as an explicit advanced option.
- Add `yap doctor` to check permissions, language assets, Whisper models, ffmpeg, disk space, and provider connectivity.
- Split the 507-line README into quick start, configuration, engines, browser, privacy, troubleshooting, and development guides.
- Provide signed/notarized release binaries and a fork-owned Homebrew tap.
- Correct the upstream/fork mismatch in `.github/workflows/Release.yml:33-34`, which still references `finnvoor/homebrew-tools` and `finnvoor/yap`.
- Keep the browser UI lightweight, but split the embedded HTML/CSS/JS into testable source modules and embed them at build time.

## What I would not change

I would **not** switch to Python, Rust, Electron, or a large web framework merely for architectural cleanliness. Swift is appropriate for Speech, Translation, AVFoundation, Core Audio, and WhisperKit.

I also would not replace the carefully measured Whisper filtering and Apple fallback with a more elaborate LLM pipeline. Those mechanisms address real failure modes and already have supporting evidence.

## Highest-value three changes

If scope were limited, I would prioritize:

1. **A pure, deterministic caption reducer with trace-replay tests.**
2. **Timestamped streaming audio with bounded buffering and a unified transcript model.**
3. **Typed configuration and lifecycle shared by CLI, browser, and MCP.**

That would preserve yap's current caption quality while making every subsequent quality improvement safer, faster to test, and easier to ship.

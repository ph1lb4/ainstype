import XCTest
@testable import AinstypeCore

final class VoiceActivityTests: XCTestCase {
    private let sr: Float = 16000
    private let params = VoiceActivity.Params()

    /// Room tone, with optional bursts of a "voice" (sine) at given times.
    private func buffer(seconds: Float, bursts: [(start: Float, length: Float)] = [], room: Float = 0.001) -> [Float] {
        var rng = SystemRandomNumberGenerator()
        var out = (0..<Int(seconds * sr)).map { _ in Float.random(in: -room...room, using: &rng) }
        for burst in bursts {
            let a = Int(burst.start * sr), b = min(out.count, Int((burst.start + burst.length) * sr))
            for i in a..<b { out[i] += 0.1 * sin(2 * .pi * 220 * Float(i) / sr) }
        }
        return out
    }

    func testRoomToneIsNotVoiced() {
        let a = VoiceActivity(buffer(seconds: 3), sampleRate: sr, params: params)
        XCTAssertFalse(a.passes(params))
        XCTAssertNil(a.lastVoicedEnd)
    }

    func testDigitalSilenceIsNotVoiced() {
        let a = VoiceActivity([Float](repeating: 0, count: 32000), sampleRate: sr, params: params)
        XCTAssertFalse(a.passes(params))
    }

    func testClickIsRejected() {
        // Loud but only 40 ms long: a key click or the hotkey itself.
        let a = VoiceActivity(buffer(seconds: 2, bursts: [(1.0, 0.04)]), sampleRate: sr, params: params)
        XCTAssertFalse(a.passes(params))
    }

    func testShortWordPasses() {
        // "Ja." is ~0.3 s of voice.
        let a = VoiceActivity(buffer(seconds: 1, bursts: [(0.2, 0.3)]), sampleRate: sr, params: params)
        XCTAssertTrue(a.passes(params))
    }

    func testRegionGateSeesOnlyNewAudio() {
        // Speech in the first second, then 4 s of room tone.
        let a = VoiceActivity(buffer(seconds: 5, bursts: [(0.2, 0.8)]), sampleRate: sr, params: params)
        XCTAssertTrue(a.passes(params))
        XCTAssertFalse(a.passes(params, from: 1.2))
        XCTAssertEqual(a.lastVoicedEnd ?? 0, 1.0, accuracy: 0.06)
    }

    func testTrimKeepsPaddingAfterLastVoice() {
        var settings = TranscriptionSettings(tuning: .improved)
        settings.sampleRate = sr
        let audio = buffer(seconds: 6, bursts: [(0.5, 1.0)])
        let a = VoiceActivity(audio, sampleRate: sr, params: params)
        let trimmed = Transcriber.trimmed(audio, activity: a, settings: settings)
        XCTAssertEqual(Float(trimmed.count) / sr, 2.8, accuracy: 0.07)  // 1.5 s voice + 0.3 s pad + 1 s guard
        XCTAssertTrue(trimmed.suffix(16000).allSatisfy { $0 == 0 })
        // Baseline never trims.
        settings.tuning = .baseline
        XCTAssertEqual(Transcriber.trimmed(audio, activity: a, settings: settings).count, audio.count)
    }
}

final class HallucinationFilterTests: XCTestCase {
    private let tuning = TranscriptionTuning.improved

    private func drop(_ text: String, voiced: Float = 2, logprob: Float = -0.2) -> String? {
        HallucinationFilter.dropReason(text: text, voicedSeconds: voiced, avgLogprob: logprob, tuning: tuning)
    }

    func testSubtitleCreditsAlwaysDropped() {
        XCTAssertEqual(drop("Untertitel von Stephanie Geiges"), "credit")
        XCTAssertEqual(drop("Untertitel im Auftrag des ZDF, 2021"), "credit")
        XCTAssertEqual(drop("Thanks for watching!"), "credit")
        XCTAssertEqual(drop("Vielen Dank fürs Zuschauen."), "credit")
        XCTAssertEqual(drop("ご視聴ありがとうございました"), "credit")
    }

    func testSoundAnnotationsDropped() {
        XCTAssertEqual(drop("*Click*"), "annotation")
        XCTAssertEqual(drop("[Applaus]"), "annotation")
        XCTAssertEqual(drop("(coughing) (sighs)"), "annotation")
        XCTAssertNil(drop("Das ist (wirklich) gut."))
    }

    func testConfidentPolitePhraseSurvives() {
        // A real "Danke." or "Thank you." must come through.
        XCTAssertNil(drop("Danke.", voiced: 0.5, logprob: -0.2))
        XCTAssertNil(drop("Thank you.", voiced: 0.6, logprob: -0.1))
        XCTAssertNil(drop("Vielen Dank.", voiced: 0.7, logprob: -0.3))
    }

    func testWeakPolitePhraseDropped() {
        XCTAssertEqual(drop("Thank you.", voiced: 0.4, logprob: -0.9), "polite")
        XCTAssertEqual(drop("Vielen Dank. Vielen Dank.", voiced: 3, logprob: -0.6), "polite")
        XCTAssertEqual(drop("Vielen Dank.", voiced: 2.9, logprob: -0.58), "polite")
    }

    func testPolitePhraseInsideDictationIsKept() {
        XCTAssertNil(drop("Thank you for the quick reply.", voiced: 2, logprob: -0.9))
        XCTAssertNil(drop("Ich wollte nur danke sagen.", voiced: 2, logprob: -0.9))
    }

    func testBaselineFiltersNothing() {
        XCTAssertNil(HallucinationFilter.dropReason(
            text: "Untertitel von Stephanie Geiges", voicedSeconds: 0, avgLogprob: -2, tuning: .baseline
        ))
    }

    func testImpossibleSpeakingRateDropped() {
        let text = String(repeating: "Das ist ein langer Satz. ", count: 6)
        XCTAssertEqual(
            Transcriber.outputDropReason(text: text, voicedSeconds: 0.3, avgLogprob: -0.2, tuning: tuning),
            tuning.maxCharsPerVoicedSecond > 0 ? "rate" : nil
        )
        XCTAssertNil(Transcriber.outputDropReason(text: text, voicedSeconds: 8, avgLogprob: -0.2, tuning: tuning))
    }
}

final class PromptBuilderTests: XCTestCase {
    /// Stand-in tokenizer: one token per 4 characters.
    private func encode(_ s: String) -> [Int] { Array(repeating: 1, count: (s.count + 3) / 4) }

    func testNoTermsNoPrompt() {
        XCTAssertNil(PromptBuilder.tokens(for: ["words": [], "names": []], encode: encode))
    }

    func testNamesFirstAndDeduplicated() {
        XCTAssertEqual(
            PromptBuilder.text(for: ["words": ["Kubernetes", "kubernetes"], "names": ["Anna"]]),
            " Anna, Kubernetes."
        )
    }

    func testPromptCappedAtWholeTerms() {
        let terms = (0..<100).map { "Term\($0)" }
        let tokens = PromptBuilder.tokens(for: ["words": terms], encode: encode) ?? []
        XCTAssertFalse(tokens.isEmpty)
        XCTAssertLessThanOrEqual(tokens.count, PromptBuilder.maxTokens)
    }
}

final class VetoTests: XCTestCase {
    private let tuning = TranscriptionTuning.veto

    private func segment(_ text: String, logprob: Float = -0.2, temperature: Float = 0) -> SegmentStat {
        SegmentStat(text: text, start: 0, end: 1, temperature: temperature, avgLogprob: logprob,
                    compressionRatio: 1, dropReason: nil)
    }

    /// Evidence for 2 s of audio where the detector heard speech or not.
    private func check(speech: Bool) -> SpeechCheck {
        let probs = [Float](repeating: speech ? 0.9 : 0.05, count: 62)
        return SpeechCheck([Float](repeating: 0, count: 32000), sampleRate: 16000, tuning: tuning,
                           probabilities: SpeechProbabilities(probabilities: probs))
    }

    private func reason(_ text: String, logprob: Float = -0.2, temperature: Float = 0, speech: Bool,
                        language: String? = "en") -> String? {
        var c = check(speech: speech)
        return Transcriber.vetoReason(text: text, segments: [segment(text, logprob: logprob, temperature: temperature)],
                                      speech: &c, language: language, allowedLanguages: ["de", "en"])
    }

    func testBaselineHasNoVeto() {
        XCTAssertFalse(TranscriptionTuning.baseline.veto)
        XCTAssertTrue(TranscriptionTuning.veto.veto)
        XCTAssertEqual(TranscriptionTuning.veto.gate, .peak)
        XCTAssertEqual(TranscriptionTuning.veto.temperatureFallbackCount, TranscriptionTuning.baseline.temperatureFallbackCount)
        XCTAssertNil(TranscriptionTuning.veto.trailingPadSeconds)
    }

    func testPoliteCloserKeptWhenSpeechHeard() {
        XCTAssertNil(reason("Thank you.", logprob: -0.9, speech: true))
    }

    func testPoliteCloserDroppedWithoutSpeech() {
        XCTAssertEqual(reason("Thank you.", speech: false), "nospeech")
    }

    func testConfidentTextKeptEvenWithoutSpeech() {
        // Conjunctive: the detector alone never drops text.
        XCTAssertNil(reason("Ich schicke dir die Unterlagen.", speech: false))
    }

    func testSuspiciousSignalsWithoutSpeech() {
        XCTAssertEqual(reason("Something odd.", logprob: -0.9, speech: false), "nospeech")
        XCTAssertEqual(reason("Something odd.", temperature: 0.2, speech: false), "nospeech")
        XCTAssertEqual(reason("Gracias.", speech: false, language: "es"), "nospeech")
        XCTAssertNil(reason("Gracias.", speech: true, language: "es"))
    }

    func testCreditsAlwaysDropped() {
        XCTAssertEqual(reason("Untertitel im Auftrag des ZDF", speech: true), "credit")
        XCTAssertEqual(reason("*cough*", speech: true), "annotation")
    }

    func testCreditSegmentDetectedOnCleanText() {
        XCTAssertEqual(Transcriber.cleanText("<|ja|><|transcribe|><|0.00|>ご視聴ありがとうございました<|2.02|><|endoftext|>"),
                       "ご視聴ありがとうございました")
        XCTAssertEqual(Transcriber.creditReason(Transcriber.cleanText("<|en|><|0.00|> *thud*<|2.04|>")), "annotation")
        XCTAssertNil(Transcriber.creditReason("Across the United States of America."))
    }

    func testDetectorModelLoadsAndHearsNoSpeechInSilence() throws {
        let detector = try XCTUnwrap(SpeechDetector.shared)
        var rng = SystemRandomNumberGenerator()
        let noise = (0..<32000).map { _ in Float.random(in: -0.001...0.001, using: &rng) }
        let probs = detector.analyze(noise)
        XCTAssertEqual(probs.probabilities.count, 32000 / SpeechDetector.frameSamples)
        XCTAssertLessThan(probs.speechSeconds(threshold: 0.5), 0.1)
    }

    func testStreamMatchesWholeBufferAnalysis() throws {
        let detector = try XCTUnwrap(SpeechDetector.shared)
        let audio = (0..<24000).map { i in 0.1 * sin(2 * Float.pi * 220 * Float(i) / 16000) }
        let whole = detector.analyze(audio).probabilities
        let stream = SpeechStream(detector: detector)
        stream.extend(Array(audio[..<10000]))
        stream.extend(audio)
        XCTAssertEqual(stream.probabilities.probabilities.count, whole.count)
        for (a, b) in zip(stream.probabilities.probabilities, whole) { XCTAssertEqual(a, b, accuracy: 1e-4) }
    }
}

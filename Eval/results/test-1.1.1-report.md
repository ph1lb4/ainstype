# Test split, WhisperKit 1.1.1

Model `openai_whisper-large-v3-v20240930_turbo_632MB`, Apple M5 Pro, macOS 27.2.
Variants: `baseline` (frozen 0.8), `improved` (ships), `improved-prompt`
(improved plus the Eval/dictionary.toml terms as Whisper prompt).

Verdict on the prompt: it works now (no more empty output) and cuts WER,
but hallucination on non-speech goes from 1.8% to 13.5% (batch) and 3.6% to
15.3% (live), mostly "Thank you.", "Sigh.", "Cough.", "Applaus", and latency
rises by about 270 ms p50. It stays off.

Versus 1.0.0 (`test-1.0.0-report.md`), `improved` is unchanged within noise:
hallucination 2.7% to 1.8%, WER all_speech 5.8% to 5.6%, latency p50 477 to
483 ms. `baseline` hallucinates more on 1.1.1 (61% to 71%, CI excludes 0) and
falls back to sampling more often (20 to 72 fallback segments): 1.1.1 decodes
noise differently, which `improved` filters out.


## batch (test split)

| metric | baseline | improved | improved-prompt |
|---|---|---|---|
| hallucination on non-speech | 71.2% (79/111, CI 62.1%-78.8%) | 1.8% (2/111, CI 0.5%-6.3%) | 13.5% (15/111, CI 8.4%-21.1%) |
| hallucinated chars / min | 79.5 | 1.6 | 10.3 |
| false rejection on speech | 0.3% (1/294) | 0.7% (2/294) | 0.3% (1/294) |
| short utterances kept / exact | 93% / 64% (n=14) | 86% / 57% (n=14) | 93% / 57% (n=14) |
| WER de | 4.8% (n=115) | 4.6% (n=115) | 3.8% (n=115) |
| CER de | 1.8% | 1.6% | 1.1% |
| WER en | 5.2% (n=125) | 5.0% (n=125) | 5.2% (n=125) |
| CER en | 2.7% | 2.3% | 2.5% |
| WER mixed | 17.5% (n=24) | 17.1% (n=24) | 16.2% (n=24) |
| CER mixed | 7.8% | 8.1% | 6.5% |
| WER terms | 17.8% (n=16) | 16.3% (n=16) | 7.0% (n=16) |
| CER terms | 3.6% | 3.3% | 2.1% |
| WER all_speech | 5.9% (n=280) | 5.6% (n=280) | 5.1% (n=280) |
| CER all_speech | 2.5% | 2.2% | 1.9% |
| insertions / ref word | 1.0% | 0.9% | 0.5% |
| dictionary term accuracy | 45% (n=22) | 50% (n=22) | 82% (n=22) |
| latency p50 / p95 | 499 / 897 ms | 483 / 916 ms | 760 / 1574 ms |
| latency p50 / p95 lt3s | 344 / 729 ms (n=20) | 344 / 527 ms (n=14) | 599 / 1180 ms (n=14) |
| latency p50 / p95 3to10s | 456 / 807 ms (n=243) | 440 / 615 ms (n=190) | 715 / 1614 ms (n=190) |
| latency p50 / p95 gt10s | 575 / 1260 ms (n=128) | 579 / 1053 ms (n=128) | 819 / 1157 ms (n=128) |
| fallback segments | 72 | 81 | 106 |
| drops polite/credit/rate | 0/0/0 | 3/0/0 | 2/0/0 |

improved minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -69.4 [-76.6, -60.4] * pts
- false rejection: +0.3 [+0.0, +1.0] pts
- WER de: -0.2 [-0.7, +0.3] pts, CER -0.2 [-0.6, +0.1] pts
- WER en: -0.2 [-1.0, +0.3] pts, CER -0.4 [-1.0, +0.1] pts
- WER mixed: -0.4 [-1.8, +0.9] pts, CER +0.3 [-0.3, +1.0] pts
- WER terms: -1.6 [-4.8, +0.0] pts, CER -0.3 [-0.9, +0.0] pts
- WER all_speech: -0.3 [-0.7, +0.1] pts, CER -0.3 [-0.6, +0.0] pts
- latency p50: -7 ms [-18, +0], p95: +55 ms [-100, +157]
- speech clips worse / better / paired: 16 / 18 / 294

improved-prompt minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -57.7 [-66.7, -47.7] * pts
- false rejection: +0.0 [+0.0, +0.0] pts
- WER de: -1.0 [-2.0, -0.2] * pts, CER -0.7 [-1.3, -0.1] * pts
- WER en: +0.0 [-0.6, +0.5] pts, CER -0.3 [-0.9, +0.2] pts
- WER mixed: -1.3 [-7.7, +3.4] pts, CER -1.3 [-4.5, +0.7] pts
- WER terms: -10.9 [-19.5, -3.9] * pts, CER -1.5 [-2.8, -0.4] * pts
- WER all_speech: -0.8 [-1.5, -0.2] * pts, CER -0.5 [-1.0, -0.2] * pts
- latency p50: +271 ms [+260, +288] *, p95: +714 ms [+397, +1030] *
- speech clips worse / better / paired: 19 / 26 / 294

## live (test split)

| metric | baseline | improved | improved-prompt |
|---|---|---|---|
| hallucination on non-speech | 75.7% (84/111, CI 66.9%-82.7%) | 3.6% (4/111, CI 1.4%-8.9%) | 15.3% (17/111, CI 9.8%-23.2%) |
| hallucinated chars / min | 97.1 | 3.3 | 13.6 |
| false rejection on speech | 0.0% (0/157) | 1.3% (2/157) | 1.3% (2/157) |
| short utterances kept / exact | 100% / 64% (n=14) | 86% / 57% (n=14) | 86% / 57% (n=14) |
| WER de | 5.5% (n=39) | 5.5% (n=39) | 4.5% (n=39) |
| CER de | 2.4% | 3.2% | 1.9% |
| WER en | 5.9% (n=67) | 5.6% (n=67) | 4.2% (n=67) |
| CER en | 3.6% | 3.4% | 2.1% |
| WER mixed | 22.1% (n=21) | 18.1% (n=21) | 14.7% (n=21) |
| CER mixed | 11.8% | 8.6% | 6.5% |
| WER terms | 17.8% (n=16) | 16.3% (n=16) | 7.0% (n=16) |
| CER terms | 3.6% | 3.3% | 2.1% |
| WER all_speech | 8.1% (n=143) | 7.4% (n=143) | 5.5% (n=143) |
| CER all_speech | 3.9% | 3.8% | 2.4% |
| insertions / ref word | 1.9% | 0.9% | 0.7% |
| dictionary term accuracy | 45% (n=22) | 50% (n=22) | 82% (n=22) |
| latency p50 / p95 | 465 / 1143 ms | 434 / 903 ms | 753 / 2151 ms |
| latency p50 / p95 lt3s | 342 / 1235 ms (n=20) | 341 / 599 ms (n=14) | 599 / 1243 ms (n=14) |
| latency p50 / p95 3to10s | 491 / 1147 ms (n=208) | 436 / 956 ms (n=156) | 771 / 2227 ms (n=156) |
| latency p50 / p95 gt10s | 438 / 837 ms (n=26) | 471 / 804 ms (n=26) | 768 / 1820 ms (n=26) |
| first text p50 / p95 | 5.72 / 10.44 s | 5.85 / 10.73 s | 6.00 / 12.07 s |
| fallback segments | 0 | 0 | 0 |
| drops polite/credit/rate | 0/0/0 | 4/0/0 | 2/0/0 |

improved minus baseline (live), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -72.1 [-80.2, -63.1] * pts
- false rejection: +1.3 [+0.0, +3.2] pts
- WER de: +0.0 [-2.1, +2.7] pts, CER +0.8 [-1.3, +4.2] pts
- WER en: -0.4 [-2.7, +2.1] pts, CER -0.2 [-2.5, +2.4] pts
- WER mixed: -3.9 [-9.5, +0.5] pts, CER -3.2 [-8.7, +0.6] pts
- WER terms: -1.6 [-4.8, +0.0] pts, CER -0.3 [-0.9, +0.0] pts
- WER all_speech: -0.7 [-2.3, +1.0] pts, CER -0.1 [-1.7, +1.6] pts
- latency p50: -11 ms [-26, +3], p95: -72 ms [-280, +155]
- speech clips worse / better / paired: 8 / 16 / 157

improved-prompt minus baseline (live), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -60.4 [-69.4, -51.4] * pts
- false rejection: +1.3 [+0.0, +3.2] pts
- WER de: -1.0 [-2.6, +0.5] pts, CER -0.6 [-1.4, +0.1] pts
- WER en: -1.7 [-3.3, -0.3] * pts, CER -1.5 [-3.0, -0.4] * pts
- WER mixed: -7.4 [-15.1, -1.0] * pts, CER -5.4 [-11.0, -0.2] * pts
- WER terms: -10.9 [-19.5, -3.9] * pts, CER -1.5 [-2.8, -0.4] * pts
- WER all_speech: -2.6 [-4.0, -1.4] * pts, CER -1.5 [-2.5, -0.7] * pts
- latency p50: +307 ms [+272, +362] *, p95: +1176 ms [+749, +1585] *
- speech clips worse / better / paired: 5 / 25 / 157

## Model check: uncompressed turbo

argmaxinc/whisperkit-coreml has no new Whisper variants since May 2025.
Its config recommends the uncompressed `openai_whisper-large-v3-v20240930`
for M2 and later. Same architecture as what ships, without compression:
`openai_whisper-large-v3-v20240930_turbo` (1.6 GB instead of 616 MB), batch,
test split, paired against the 632 MB model:

| metric | improved 632 MB | improved 1.6 GB | delta, 95% CI |
|---|---|---|---|
| hallucination on non-speech | 1.8% (2/111) | 4.5% (5/111) | +2.7 [-0.9, +6.3] pts |
| WER all_speech | 5.6% | 5.2% | -0.4 [-1.1, +0.2] pts |
| WER de / en / mixed | 4.6 / 5.0 / 17.1% | 3.6 / 4.9 / 19.7% | de -1.0 *, mixed +2.6 * |
| latency p50 / p95 | 483 / 916 ms | 450 / 919 ms | -37 ms * / +42 ms |

No clear win for 2.6 times the download, so the app keeps the 632 MB model.

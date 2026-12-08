# Real speech, WhisperKit 1.1.1

Model `openai_whisper-large-v3-v20240930_turbo_632MB`, Apple M5 Pro, macOS 27.2.
These clips were never used for tuning, so all of them count (`--split all`).
Live mode replays clips up to 12 s.

## Your voice memos (private, aggregates only)

87 memos (2019 to 2025, about 52 min) cut at silence into 242 utterances.
large-v3 (non-turbo, temperature 0) and Apple SpeechTranscriber agree within
5% WER on 105 of them (`vm_speech`, 92 de, 13 en). 110 disagree and wait in
`Eval/data/voicememos/review.tsv`, 27 had words from neither and count as
non-speech. Non-speech (`vm_nonspeech`, 61 clips): 34 quiet gaps of at least
1 s where Apple hears nothing, plus those 27 loud segments.

The references come from Whisper and only cover utterances that two
recognizers got the same, so WER here is low by construction and only good
for comparing variants. Hallucination on non-speech needs no reference and
is the most trustworthy number in this section.


### batch

| metric | baseline | improved | improved-prompt |
|---|---|---|---|
| hallucination on non-speech | 54.1% (33/61, CI 41.7%-66.0%) | 1.6% (1/61, CI 0.3%-8.7%) | 6.6% (4/61, CI 2.6%-15.7%) |
| hallucinated chars / min | 86.2 | 2.1 | 6.6 |
| false rejection on speech | 0.0% (0/105) | 2.9% (3/105) | 4.8% (5/105) |
| WER vm_speech | 1.6% (n=105) | 2.2% (n=105) | 3.8% (n=105) |
| CER vm_speech | 0.6% | 1.0% | 2.9% |
| latency p50 / p95 | 627 / 903 ms | 626 / 913 ms | 912 / 1841 ms |
| latency p50 / p95 lt3s | 503 / 755 ms (n=41) | 390 / 489 ms (n=19) | 655 / 2072 ms (n=19) |
| latency p50 / p95 3to10s | 537 / 727 ms (n=53) | 528 / 649 ms (n=42) | 804 / 1518 ms (n=42) |
| latency p50 / p95 gt10s | 753 / 924 ms (n=63) | 762 / 926 ms (n=62) | 1019 / 1182 ms (n=62) |
| fallback segments | 35 | 53 | 131 |
| drops polite/credit/rate | 0/0/0 | 0/0/0 | 1/0/0 |

improved minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -52.5 [-63.9, -41.0] * pts
- false rejection: +2.9 [+0.0, +6.7] pts
- WER vm_speech: +0.6 [+0.1, +1.3] * pts, CER +0.4 [+0.0, +0.9] * pts
- latency p50: -17 ms [-64, +1], p95: +8 ms [-7, +62]
- speech clips worse / better / paired: 7 / 1 / 105

improved-prompt minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -47.5 [-60.7, -34.4] * pts
- false rejection: +4.8 [+1.0, +9.5] * pts
- WER vm_speech: +2.3 [+0.2, +5.8] * pts, CER +2.3 [+0.3, +6.1] * pts
- latency p50: +268 ms [+245, +307] *, p95: +936 ms [+268, +1240] *
- speech clips worse / better / paired: 13 / 3 / 105

### live

| metric | baseline | improved |
|---|---|---|
| hallucination on non-speech | 59.3% (35/59, CI 46.6%-70.9%) | 1.7% (1/59, CI 0.3%-9.0%) |
| hallucinated chars / min | 116.3 | 1.0 |
| false rejection on speech | 0.0% (0/59) | 5.1% (3/59) |
| WER vm_speech | 3.7% (n=59) | 5.9% (n=59) |
| CER vm_speech | 1.5% | 3.8% |
| latency p50 / p95 | 532 / 1420 ms | 465 / 832 ms |
| latency p50 / p95 lt3s | 632 / 2226 ms (n=41) | 428 / 753 ms (n=19) |
| latency p50 / p95 3to10s | 530 / 831 ms (n=53) | 466 / 919 ms (n=42) |
| latency p50 / p95 gt10s | 482 / 815 ms (n=15) | 466 / 877 ms (n=15) |
| first text p50 / p95 | 6.77 / 9.90 s | 6.77 / 9.90 s |
| fallback segments | 0 | 0 |
| drops polite/credit/rate | 0/0/0 | 1/0/0 |

improved minus baseline (live), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -57.6 [-69.5, -45.8] * pts
- false rejection: +5.1 [+0.0, +11.9] pts
- WER vm_speech: +2.2 [-0.4, +5.7] pts, CER +2.2 [+0.1, +5.5] * pts
- latency p50: -37 ms [-93, -10] *, p95: -3 ms [-483, +220]
- speech clips worse / better / paired: 5 / 3 / 59

## VoxPopuli de / en (CC0, exact transcripts)

130 utterances per language from the European Parliament, spontaneous-ish
speech, many non-native English speakers. No non-speech clips here.


### batch

| metric | baseline | improved | improved-prompt |
|---|---|---|---|
| false rejection on speech | 1.2% (3/260) | 4.6% (12/260) | 4.6% (12/260) |
| WER vox_de | 12.7% (n=130) | 14.4% (n=130) | 20.1% (n=130) |
| CER vox_de | 8.9% | 10.7% | 15.9% |
| WER vox_en | 17.7% (n=130) | 18.0% (n=130) | 16.1% (n=130) |
| CER vox_en | 12.2% | 13.2% | 11.5% |
| latency p50 / p95 | 507 / 755 ms | 512 / 893 ms | 763 / 1704 ms |
| latency p50 / p95 lt3s | 391 / 429 ms (n=32) | 393 / 518 ms (n=31) | 647 / 687 ms (n=31) |
| latency p50 / p95 3to10s | 486 / 622 ms (n=159) | 485 / 1270 ms (n=158) | 741 / 1722 ms (n=158) |
| latency p50 / p95 gt10s | 644 / 833 ms (n=69) | 643 / 827 ms (n=69) | 873 / 1204 ms (n=69) |
| fallback segments | 10 | 36 | 78 |
| drops polite/credit/rate | 0/0/0 | 0/0/0 | 1/0/0 |

improved minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- false rejection: +3.5 [+1.5, +5.8] * pts
- WER vox_de: +1.6 [-0.7, +4.8] pts, CER +1.8 [-0.5, +5.2] pts
- WER vox_en: +0.3 [-2.1, +2.9] pts, CER +1.0 [-1.2, +3.6] pts
- latency p50: +5 ms [-1, +19], p95: +138 ms [+0, +560] *
- speech clips worse / better / paired: 7 / 7 / 260

improved-prompt minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- false rejection: +3.5 [+0.8, +6.5] * pts
- WER vox_de: +7.3 [+3.2, +12.2] * pts, CER +7.0 [+2.9, +12.2] * pts
- WER vox_en: -1.6 [-5.9, +2.7] pts, CER -0.7 [-4.7, +3.5] pts
- latency p50: +256 ms [+244, +268] *, p95: +949 ms [+269, +1096] *
- speech clips worse / better / paired: 28 / 25 / 260

### live

| metric | baseline | improved |
|---|---|---|
| false rejection on speech | 1.4% (3/212) | 4.2% (9/212) |
| WER vox_de | 14.1% (n=110) | 14.8% (n=110) |
| CER vox_de | 9.4% | 10.7% |
| WER vox_en | 20.8% (n=102) | 20.7% (n=102) |
| CER vox_en | 13.7% | 14.6% |
| latency p50 / p95 | 476 / 910 ms | 473 / 945 ms |
| latency p50 / p95 lt3s | 408 / 676 ms (n=32) | 408 / 999 ms (n=31) |
| latency p50 / p95 3to10s | 485 / 922 ms (n=159) | 476 / 950 ms (n=158) |
| latency p50 / p95 gt10s | 475 / 639 ms (n=21) | 476 / 767 ms (n=21) |
| first text p50 / p95 | 6.06 / 9.85 s | 6.17 / 9.77 s |
| fallback segments | 0 | 0 |
| drops polite/credit/rate | 0/0/0 | 0/0/0 |

improved minus baseline (live), paired, 95% bootstrap CI (* = CI excludes 0):

- false rejection: +2.8 [+0.9, +5.2] * pts
- WER vox_de: +0.7 [-2.0, +4.1] pts, CER +1.2 [-1.3, +4.6] pts
- WER vox_en: -0.1 [-5.6, +5.5] pts, CER +0.9 [-3.4, +5.6] pts
- latency p50: -4 ms [-18, +5], p95: +35 ms [-53, +605]
- speech clips worse / better / paired: 12 / 19 / 212

## What this shows

- Hallucination on real-mic non-speech drops from 54% to 1.6% (batch) and
  59% to 1.7% (live), as on the synthetic set.
- `improved` rejects more real speech than `baseline`: VoxPopuli 4.6% vs
  1.2% (batch, CI excludes 0), voice memos 2.9% vs 0%. Two causes: the
  voiced gate drops quiet speech (voice memos recorded at a distance, 0.1 to
  0.3 s counted as voiced), and with only one temperature fallback and the
  fallback filter, a failed first decode ends empty. On accented English,
  language detection picks fr, and the de/en restriction then sometimes
  decodes in de, which fails and is dropped.
- WER: no significant difference on VoxPopuli; on voice memos `improved` is
  0.6 pts worse in batch (7 clips worse, 1 better).
- The dictionary prompt makes things worse on real speech: VoxPopuli de WER
  +7.3 pts, voice memo WER +2.3 pts, more false rejections, +260 ms.

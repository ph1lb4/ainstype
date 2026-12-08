# Veto-only filtering, WhisperKit 1.1.1

Model `openai_whisper-large-v3-v20240930_turbo_632MB`, Apple M5 Pro, macOS 27.2.

## Verdict

`veto` ships as the default. It decodes exactly like `baseline` (0.8) and
only drops output: before decoding when the energy gate and Silero VAD both
find no speech, after decoding when Silero heard no speech and the text
looks invented. Credit and sound-annotation segments ("*cough*",
"Untertitel...") are always removed. Hallucination on non-speech falls from
70% to 1.8% (test split) and from about 50% to 7% (voice memos), in batch
and live. Across all confirmation runs no speech clip was emptied by a veto.

It does not pass the strict per-cell gate in every run, and neither does
baseline against itself. Temperature fallback samples with an unseeded
generator, so a few clips flip between two runs of identical code: a
second baseline run fails 9 cells of the same gate in each run. All of
veto's failing cells come from clips where no veto fired (WhisperKit gave
up after every temperature, or sampled different words), and their size
matches the baseline-vs-baseline noise floor. `improved`, which loses real
speech through its gate and fallback cap, stays behind
`transcription.tuning = "improved"`.

## Method

- Tuned on dev only: test-split `dev` clips, the 260 VoxPopuli clips
  already used before, voice memo dev memos (50/50 split by memo). Thresholds
  frozen after dev: Silero speech at least 0.1 s at p >= 0.5, logprob
  -0.7, suspicious = polite closer, low logprob, any temperature fallback,
  or a language outside de/en.
- Confirmation: test split; a fresh VoxPopuli draw (254 clips from the
  validation parquet, no overlap, `vox2`); voice memo test memos (43
  speech, 43 non-speech); the 63 test-memo `review.tsv` rows (`review`, hard
  quiet utterances without reference). Each run interleaves `baseline`,
  `baseline-repeat` (noise floor) and the candidate per clip.
- Run 1 found a bug on confirmation data: a credit hallucinated by a
  sampled fallback after real speech dropped the whole output. Fixed
  structurally (drop that segment only), then run 2 repeated everything.
  Run 3 is batch only, for `veto-retry`.
- Gate (`Eval/gate.py`): no speech clip emptied by a veto and no more
  emptied than the noise floor; false rejection and short utterances no
  worse; hallucination lower, significant by sign test; WER/CER not worse
  by sign test and CI upper bound within +0.3 pts or the noise floor; median
  paired latency delta at most +30 ms.

## Ablation (dev, batch unless noted)

| variant | hallucination main dev | voice memo dev | speech emptied | WER | latency median delta |
|---|---|---|---|---|---|
| baseline | 66% (51/77) | 61% (11/18) | - | main 5.8%, vox de/en 12.8/17.0%, vm 1.4% | - |
| credits/annotations only (offline) | 35% (27/77) | 61% | 0 | = baseline | 0 |
| veto-pre (energy and Silero skip decode) | 38% (29/77) | - | 0 | +0.06 pts (noise) | 0 ms |
| veto-post (drop after decode) | 1.3% (1/77) | - | 0 | +0.03 pts (noise) | +1 ms |
| veto (both, ships) | 1.3% (1/77) | 11% (2/18) | 0 by a veto | +-0 (vox de +1.6 from 2 give-up clips, noise) | 0 ms |
| veto, live (dev) | 70% to 1.3% | 59% to 18% | 0 | all_speech -0.27 pts | +2 ms |
| veto-lang (retry other allowed language, keep higher logprob) | 1.3% | 5.6% | 0 by a veto | vox en -3.2 pts (8 better, 1 worse), vm -0.15 | 0 ms, p95 +250 ms on vox |
| veto-trim (plus trailing-silence trim) | - | 11% | vm 1, vox FR 1.5% to 2.7% | vm +0.2, vox en +1.2 | +1 ms |
| veto-retry (decode once more when WhisperKit gives up but Silero heard speech) | 1.3% | 17% (3/18) | 0 | vox de -0.7, en -1.2 | fires on 0.5% of clips |
| improved (old, all splits) | 1.8% (test) | 1.6% | vox FR 1.2% to 4.6%, vm 0% to 2.9% | vm +0.6 pts (CI excludes 0) | 0 ms |

Offline on dev decodes, the post-decode signals add up: blocklist plus low
logprob left 7 of 77 hallucinations, adding "any fallback" and "language
outside de/en" left 1. The Silero threshold (0.05 to 0.3 s) and logprob
cutoff (-0.5 to -1.0) did not matter on dev. Trim costs real speech and
was dropped. Language retry helps accented English but was confirmed in
batch only and adds a second and third decode on about 4% of VoxPopuli
clips, so it stays off (`"veto-lang"`).

## Gate, run 2 (confirmation, veto vs baseline)

The noise floor column is the second baseline run of the same session.
Batch and live have their own baseline rows.

| dataset | mode | metric | baseline | veto | noise floor (baseline run 2) | pass |
|---|---|---|---|---|---|---|
| main | batch | speech clips emptied (by a veto) | - | 1 (0) | 0 | FAIL |
| main | batch | false rejection | 0.0% | 0.3% | 0.0% | FAIL |
| main | batch | short utterances kept | 14/14 | 13/14 | 14/14 | FAIL |
| main | batch | hallucination on non-speech | 70.3% | 1.8% (p=5e-22) | 72.1% | pass |
| main | batch | WER / CER de | 4.7% / 1.7% | 4.7% / 1.7%, delta +0.09 [+0.00, +0.27], worse/better 1/0 | WER delta +0.17 [+0.00, +0.39] | pass |
| main | batch | WER / CER en | 5.2% / 2.7% | 5.1% / 2.5%, delta -0.12 [-0.28, +0.00], worse/better 0/3 | WER delta +0.00 [-0.12, +0.12] | pass |
| main | batch | WER / CER mixed | 17.5% / 7.8% | 17.5% / 7.8%, delta +0.00 [+0.00, +0.00], worse/better 0/0 | WER delta +0.00 [+0.00, +0.00] | pass |
| main | batch | WER / CER terms | 17.8% / 3.6% | 17.8% / 3.6%, delta +0.00 [+0.00, +0.00], worse/better 0/0 | WER delta +0.00 [+0.00, +0.00] | pass |
| main | batch | WER / CER all_speech | 5.8% / 2.4% | 5.8% / 2.4%, delta -0.02 [-0.11, +0.09], worse/better 1/3 | WER delta +0.08 [-0.02, +0.19] | pass |
| main | batch | latency p50 / p95, median paired delta | 524 / 1144 ms | 525 / 1228 ms, +0 ms | - | pass |
| main | live | speech clips emptied (by a veto) | - | 0 (0) | 0 | pass |
| main | live | false rejection | 0.0% | 0.0% | 0.0% | pass |
| main | live | short utterances kept | 14/14 | 14/14 | 14/14 | pass |
| main | live | hallucination on non-speech | 73.0% | 1.8% (p=7e-23) | 73.0% | pass |
| main | live | WER / CER de | 5.3% / 2.3% | 4.7% / 2.1%, delta -0.64 [-1.59, +0.16], worse/better 1/4 | WER delta -0.16 [-0.72, +0.34] | FAIL |
| main | live | WER / CER en | 7.2% / 4.3% | 4.5% / 2.4%, delta -2.73 [-6.81, +0.00], worse/better 2/12 | WER delta -1.59 [-5.47, +1.27] | pass |
| main | live | WER / CER mixed | 22.5% / 11.9% | 19.1% / 8.8%, delta -3.43 [-8.22, +0.00], worse/better 0/3 | WER delta -1.47 [-3.92, +0.00] | pass |
| main | live | WER / CER terms | 17.8% / 3.6% | 17.8% / 3.6%, delta +0.00 [+0.00, +0.00], worse/better 0/0 | WER delta +0.00 [+0.00, +0.00] | pass |
| main | live | WER / CER all_speech | 8.8% / 4.3% | 6.8% / 2.9%, delta -2.01 [-4.10, -0.36], worse/better 3/19 | WER delta -1.05 [-3.17, +0.56] | pass |
| main | live | latency p50 / p95, median paired delta | 458 / 1044 ms | 456 / 949 ms, +2 ms | - | pass |
| vox2 | batch | speech clips emptied (by a veto) | - | 2 (0) | 0 | FAIL |
| vox2 | batch | false rejection | 0.8% | 1.6% | 0.8% | FAIL |
| vox2 | batch | WER / CER vox_de | 16.6% / 12.8% | 17.2% / 13.7%, delta +0.69 [+0.00, +2.19], worse/better 1/0 | WER delta +0.00 [+0.00, +0.00] | FAIL |
| vox2 | batch | WER / CER vox_en | 12.3% / 7.2% | 12.3% / 7.2%, delta +0.00 [+0.00, +0.00], worse/better 0/0 | WER delta +0.00 [+0.00, +0.00] | pass |
| vox2 | batch | latency p50 / p95, median paired delta | 533 / 858 ms | 527 / 907 ms, -0 ms | - | pass |
| vox2 | live | speech clips emptied (by a veto) | - | 1 (0) | 0 | FAIL |
| vox2 | live | false rejection | 0.0% | 0.5% | 0.0% | FAIL |
| vox2 | live | WER / CER vox_de | 13.5% / 8.5% | 13.1% / 8.7%, delta -0.40 [-2.44, +1.91], worse/better 2/5 | WER delta +0.07 [-2.22, +2.63] | FAIL |
| vox2 | live | WER / CER vox_en | 13.8% / 7.9% | 15.5% / 9.0%, delta +1.71 [-0.85, +4.71], worse/better 8/5 | WER delta +1.93 [-0.45, +4.67] | FAIL |
| vox2 | live | latency p50 / p95, median paired delta | 530 / 912 ms | 527 / 1015 ms, +3 ms | - | pass |
| vm | batch | speech clips emptied (by a veto) | - | 0 (0) | 0 | pass |
| vm | batch | false rejection | 0.0% | 0.0% | 0.0% | pass |
| vm | batch | hallucination on non-speech | 53.5% | 7.0% (p=2e-06) | 48.8% | pass |
| vm | batch | WER / CER vm_speech | 2.0% / 0.7% | 2.0% / 0.7%, delta +0.00 [+0.00, +0.00], worse/better 0/0 | WER delta +0.00 [+0.00, +0.00] | pass |
| vm | batch | latency p50 / p95, median paired delta | 549 / 858 ms | 555 / 856 ms, -0 ms | - | pass |
| vm | live | speech clips emptied (by a veto) | - | 0 (0) | 0 | pass |
| vm | live | false rejection | 0.0% | 0.0% | 0.0% | pass |
| vm | live | hallucination on non-speech | 45.2% | 7.1% (p=1e-04) | 47.6% | pass |
| vm | live | WER / CER vm_speech | 4.1% / 1.3% | 4.1% / 1.1%, delta +0.00 [-0.98, +1.14], worse/better 1/2 | WER delta -0.23 [-1.04, +0.49] | FAIL |
| vm | live | latency p50 / p95, median paired delta | 521 / 1120 ms | 520 / 1109 ms, +2 ms | - | pass |
| review | batch | speech clips emptied (by a veto) | - | 1 (0) | 2 | pass |
| review | batch | latency p50 / p95, median paired delta | 473 / 914 ms | 480 / 1207 ms, +2 ms | - | pass |
| review | live | speech clips emptied (by a veto) | - | 1 (0) | 2 | pass |
| review | live | latency p50 / p95, median paired delta | 479 / 1715 ms | 481 / 1850 ms, +2 ms | - | pass |

All 12 failing cells:

- main batch false rejection / short utterances (1 clip), vox2 batch and
  live false rejection (2 and 1 clips), vox2 batch WER de: WhisperKit gave
  up after all fallback temperatures and returned nothing, in a decode the
  veto never touched (dropReason none). In run 3 (batch) baseline had 4
  such clips on vox2 and veto 2, and veto passed the whole batch gate.
- live WER cells (main de, vox2 de and en, vm): bootstrap CI upper bounds
  above +0.3 pts with point estimates mostly better (main live all_speech
  -2.0 pts, 19 clips better, 3 worse). The second baseline run shows CIs
  just as wide (vox2 en +1.93 [-0.45, +4.67]).

## Run 3 (batch only)

`veto` passes every batch cell on all four confirmation sets (with the
noise floor rule). `veto-retry` passes too: false rejection on vox2 1.6% to
1.2%, the retry fired on 12 of 808 decodes, median latency +0 ms.
Hallucination 1.8% (2/111) on test non-speech versus 0.9% for veto.
`veto-retry` has no live confirmation yet, so it is not the default.

## Still blocked

- A strict per-cell "nothing worse in any single run" gate cannot be met by
  any variant that decodes again, including baseline itself, while
  WhisperKit's fallback sampling is unseeded (`Float.random` in
  `TokenSampler`). Seeding needs a WhisperKit patch.
- Promote `veto-retry` once a live confirmation run passes.
- `veto-lang`: the WER win on accented English is real on dev and batch,
  but p95 latency grows on the clips it fires on.

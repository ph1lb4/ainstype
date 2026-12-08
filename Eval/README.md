# Transcription eval

Measures what ainstype types for a set of clips, for two or more variants of
the transcription code, in batch and live mode. Use it before changing
anything that touches transcription quality.

Everything runs locally. Audio and per-clip results (they contain
transcripts) live in `Eval/data/` and `Eval/results/raw/`, which are
gitignored. Only aggregate numbers get committed.

## What it measures

- **Hallucination rate**: share of non-speech clips (silence, noise, typing,
  breathing, coughing, ...) that produce any text. Should be 0.
- **False rejection**: share of speech clips that produce no text.
- **Short utterances**: "Ja.", "Danke.", "Thank you." must survive.
- **WER / CER** per language (de, en, mixed German with English terms) and
  dictionary term accuracy.
- **Latency**: batch is release to text. Live is release to final text,
  including a decode that was still running at release, plus time to the
  first typed text.

Variants are defined in `Sources/AinstypeCore/TranscriptionTuning.swift`.
`baseline` is the frozen 0.8 behaviour. `ainstype-eval verify-baseline`
checks it still matches a verbatim copy of the 0.8 code. Decodes that fall
back to a higher temperature sample with an unseeded random generator, so a
few noise clips can differ between two runs of the same code. Those are
listed as `noise` when the 0.8 code also disagrees with itself; speech clips
should all be `same`. `improved-prompt` is `improved` with the dictionary
terms as Whisper prompt (off in the app, see the 1.1.1 report).

Thresholds are tuned on the `dev` split. Report numbers on `test`. Splits
are fixed by a hash of the clip ID.

## Record your own clips

Synthetic voices and public data only go so far. Your own voice, mic and
room are what count. Record a few clips per category (Terminal needs
microphone access):

```bash
swift build -c release --product ainstype-eval
.build/release/ainstype-eval record --category de
.build/release/ainstype-eval record --category en
.build/release/ainstype-eval record --category mixed
.build/release/ainstype-eval record --category short
.build/release/ainstype-eval record --category nonspeech
```

Each clip is saved as `Eval/data/user/<category>/<name>.wav` with the
sentence you read in `<name>.txt`. If you said something else, fix the
`.txt`. You can also drop in your own WAV files with a matching `.txt`.
`nonspeech` clips are expected to produce no text.

Then run only your clips (all of them, both splits):

```bash
.build/release/ainstype-eval run --categories user_de,user_en,user_mixed,user_short,user_nonspeech \
  --variants baseline,improved --out Eval/results/raw/user.jsonl
python3 -I Eval/report.py Eval/results/raw/user.jsonl --split all
```

## Rebuild the public eval set

Downloads, about 1.4 GB, into `Eval/data/downloads/`:

```bash
hf download google/fleurs --repo-type dataset --local-dir Eval/data/downloads/fleurs \
  data/de_de/dev.tsv data/de_de/audio/dev.tar.gz data/en_us/dev.tsv data/en_us/audio/dev.tar.gz
curl -L -o Eval/data/downloads/esc50/esc50.zip https://github.com/karoldvl/ESC-50/archive/master.zip
# VoxPopuli: streams the first 320 rows of each test parquet (about 350 MB), not the 1.9 GB files
uv run --with pyarrow --with fsspec --with aiohttp python -I Eval/build_dataset.py --fetch-voxpopuli
python3 -I Eval/build_dataset.py
```

FLEURS is CC BY 4.0. ESC-50 is CC BY-NC 3.0: use it for evaluation only and
never commit its audio. VoxPopuli (European Parliament speeches) is CC0; the
`vox_de` and `vox_en` categories keep 130 utterances per language whose raw
transcript matches the normalized one word for word (no numbers, no missing
edge words), at most 3 per speaker. `say` voices and ffmpeg noise are
generated locally. VoxPopuli and voice memo clips were never used for tuning,
so report them with `--split all`.

## Real voice: your Voice Memos

Your own mic, room and way of talking, from Apple Voice Memos. Everything
lives in `Eval/data/voicememos/` (gitignored). The Voice Memos folder is only
read. Never commit or upload the audio, transcripts or per-clip results; only
aggregate numbers.

```bash
python3 -I Eval/voicememos.py convert    # 16 kHz WAV copies
python3 -I Eval/voicememos.py segment    # utterances and non-speech gaps, cut at silence
swift build -c release --product ainstype-eval
.build/release/ainstype-eval run --manifest Eval/data/voicememos/candidates.jsonl \
  --categories vm_candidate,vm_gap_candidate --variants reference --modes batch \
  --model openai_whisper-large-v3_turbo --out Eval/data/voicememos/whisper.jsonl
python3 -I Eval/voicememos.py apple-input
swift Eval/apple_transcribe.swift Eval/data/voicememos/apple_input.tsv Eval/data/voicememos/apple.jsonl
python3 -I Eval/voicememos.py consensus  # manifest.jsonl + review.tsv
```

There is no ground truth. Each utterance is transcribed by Whisper large-v3
(not turbo, temperature 0, no filters) and by Apple's on-device
SpeechTranscriber (macOS 26+). Where both agree within 5% WER, the large-v3
text becomes the reference (`voicememo:consensus`). The rest lands in
`review.tsv`, sorted by how close the two are. Type the right text into the
`corrected` column (or `SKIP`) and run `consensus` again: those rows become
`voicememo:reviewed`.

Consensus references lean toward Whisper and drop exactly the hard
utterances, so WER on `vm_speech` compares variants against each other. It
is not an absolute error rate.

Non-speech (`vm_nonspeech`): gaps of at least 1 s with nothing above the
memo's noise floor plus 8 dB, at least 0.4 s from speech, where Apple hears
no word (`voicememo:gap`), plus segments loud enough to look like speech in
which neither recognizer hears a word, like handling noise
(`voicememo:loud`).

```bash
.build/release/ainstype-eval run --manifest Eval/data/voicememos/manifest.jsonl \
  --categories vm_speech,vm_nonspeech --variants baseline,improved --modes batch,live \
  --live-max-seconds 12 --out Eval/data/voicememos/results.jsonl
python3 -I Eval/report.py Eval/data/voicememos/results.jsonl --split all
```

## Full run

```bash
.build/release/ainstype-eval run --split test --variants baseline,improved --modes batch,live \
  --live-sources fleurs,tts,tts_tail,esc50,synthetic --live-max-seconds 12 \
  --out Eval/results/raw/test.jsonl
python3 -I Eval/report.py Eval/results/raw/test.jsonl --json Eval/results/test-summary.json
```

The test split skips VoxPopuli in live mode (`--live-sources`). Run it on
its own, all clips:

```bash
.build/release/ainstype-eval run --categories vox_de,vox_en --variants baseline,improved \
  --modes batch,live --live-max-seconds 12 --out Eval/results/raw/vox.jsonl
python3 -I Eval/report.py Eval/results/raw/vox.jsonl --split all
```

Latest results: `Eval/results/test-1.1.1-report.md` and
`Eval/results/realspeech-1.1.1-report.md`.

Live mode is replayed in real time, so a full run takes a while. Close other
heavy apps so latency numbers are not skewed.

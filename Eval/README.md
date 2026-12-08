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
checks it still matches a verbatim copy of the 0.8 code.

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

Downloads, about 1 GB, into `Eval/data/downloads/`:

```bash
hf download google/fleurs --repo-type dataset --local-dir Eval/data/downloads/fleurs \
  data/de_de/dev.tsv data/de_de/audio/dev.tar.gz data/en_us/dev.tsv data/en_us/audio/dev.tar.gz
curl -L -o Eval/data/downloads/esc50/esc50.zip https://github.com/karoldvl/ESC-50/archive/master.zip
python3 -I Eval/build_dataset.py
```

FLEURS is CC BY 4.0. ESC-50 is CC BY-NC 3.0: use it for evaluation only and
never commit its audio. `say` voices and ffmpeg noise are generated locally.

## Full run

```bash
.build/release/ainstype-eval run --split test --variants baseline,improved --modes batch,live \
  --live-sources fleurs,tts,tts_tail,esc50,synthetic --live-max-seconds 12 \
  --out Eval/results/raw/test.jsonl
python3 -I Eval/report.py Eval/results/raw/test.jsonl --json Eval/results/test-summary.json
```

Live mode is replayed in real time, so a full run takes a while. Close other
heavy apps so latency numbers are not skewed.

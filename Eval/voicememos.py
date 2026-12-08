#!/usr/bin/env python3
"""Real-voice eval set from your own Apple Voice Memos. Everything stays local
in the gitignored Eval/data/voicememos/. Never commit or upload its audio,
transcripts or per-clip results: only aggregate numbers.

There is no ground truth, so references are pseudo-references from two
independent recognizers. Where large-v3 (non-turbo Whisper) and Apple's
on-device recognizer agree closely, the large-v3 text becomes the reference
(source=consensus). The rest goes to review.tsv for you to correct by hand.
Consensus references lean toward Whisper, so WER on this set is a relative
comparison between variants, not an absolute error rate.

Steps (run from the repository root):

    # 1. Convert (read only: the Voice Memos folder is never modified)
    python3 -I Eval/voicememos.py convert
    # 2. Cut utterances and non-speech gaps at silence
    python3 -I Eval/voicememos.py segment
    # 3. Pseudo-references
    .build/release/ainstype-eval run --manifest Eval/data/voicememos/candidates.jsonl \\
        --categories vm_candidate,vm_gap_candidate --variants reference --modes batch \\
        --model openai_whisper-large-v3_turbo --out Eval/data/voicememos/whisper.jsonl
    python3 -I Eval/voicememos.py apple-input
    swift Eval/apple_transcribe.swift Eval/data/voicememos/apple_input.tsv Eval/data/voicememos/apple.jsonl
    # 4. Consensus manifest + review.tsv
    python3 -I Eval/voicememos.py consensus

After editing review.tsv (fill the "corrected" column, or write SKIP), run
`consensus` again: corrected rows become source=reviewed.
"""
import array
import json
import math
import os
import re
import subprocess
import sys
import unicodedata
import wave
from pathlib import Path

ROOT = Path.cwd() / "Eval"
DATA = ROOT / "data"
VM = DATA / "voicememos"
SOURCE = Path.home() / "Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings"
SR = 16000
FRAME = 320  # 20 ms

# Segmentation
MERGE_GAP = 0.3       # voiced frames closer than this form one region
MIN_REGION = 0.2      # shorter voiced regions are clicks
UTTER_GAP = 0.7       # pause that ends an utterance
MAX_UTTER = 20.0      # split longer utterances at their longest pause
MIN_UTTER = 0.8
LEAD, TAIL = 0.25, 0.35
GAP_MARGIN = 0.4      # keep this far away from speech for non-speech clips
GAP_DB = 8            # non-speech: nothing louder than the noise floor plus this
MIN_GAP = 1.0
MAX_GAP = 8.0
AGREE_WER = 0.05


def convert():
    out = VM / "full"
    out.mkdir(parents=True, exist_ok=True)
    n = 0
    for src in sorted(SOURCE.glob("*.m4a")):
        dst = out / (src.stem.replace(" ", "_") + ".wav")
        if dst.exists():
            continue
        # ffmpeg only reads the source file.
        subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-n", "-i", str(src),
                        "-ac", "1", "-ar", str(SR), "-c:a", "pcm_s16le", str(dst)], check=False)
        n += 1
    print(f"converted {n} memos")


def read_wav(path):
    with wave.open(str(path)) as w:
        assert w.getframerate() == SR and w.getnchannels() == 1 and w.getsampwidth() == 2
        a = array.array("h")
        a.frombytes(w.readframes(w.getnframes()))
    return a


def write_wav(path, samples):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(samples.tobytes())


def frame_db(a):
    out = []
    for i in range(0, len(a) - FRAME + 1, FRAME):
        s = 0
        for x in a[i:i + FRAME]:
            s += x * x
        rms = math.sqrt(s / FRAME) / 32768
        out.append(20 * math.log10(rms) if rms > 0 else -120.0)
    return out


def regions(voiced, step):
    """Runs of True as (start_s, end_s), merged across short gaps."""
    runs, start = [], None
    for i, v in enumerate(voiced + [False]):
        if v and start is None:
            start = i
        elif not v and start is not None:
            runs.append([start * step, i * step])
            start = None
    merged = []
    for r in runs:
        if merged and r[0] - merged[-1][1] < MERGE_GAP:
            merged[-1][1] = r[1]
        else:
            merged.append(r)
    return [r for r in merged if r[1] - r[0] >= MIN_REGION]


def split_long(group):
    """group: list of regions. Split at the longest pause until short enough."""
    if group[-1][1] - group[0][0] <= MAX_UTTER or len(group) == 1:
        return [group]
    gaps = [(group[i + 1][0] - group[i][1], i) for i in range(len(group) - 1)]
    _, i = max(gaps)
    return split_long(group[:i + 1]) + split_long(group[i + 1:])


def segment():
    cands = []
    stats = dict(memos=0, speech=0, gaps=0, speech_s=0.0, gap_s=0.0)
    for wav in sorted((VM / "full").glob("*.wav")):
        a = read_wav(wav)
        dur = len(a) / SR
        if dur < 1:
            continue
        db = frame_db(a)
        floor = sorted(db)[len(db) // 10]
        thr = max(floor + 12, -60)
        step = FRAME / SR
        regs = regions([d > thr for d in db], step)
        memo = wav.stem
        stats["memos"] += 1
        # Utterances
        groups, cur = [], []
        for r in regs:
            if cur and r[0] - cur[-1][1] >= UTTER_GAP:
                groups.append(cur)
                cur = []
            cur.append(r)
        if cur:
            groups.append(cur)
        utts = [g for grp in groups for g in split_long(grp)]
        k = 0
        for gi, g in enumerate(utts):
            s, e = g[0][0], g[-1][1]
            if e - s < MIN_UTTER:
                continue
            prev_end = utts[gi - 1][-1][1] if gi else 0
            next_start = utts[gi + 1][0][0] if gi + 1 < len(utts) else dur
            s = max(s - LEAD, (s + prev_end) / 2, 0)
            e = min(e + TAIL, (e + next_start) / 2, dur)
            dst = VM / f"seg/{memo}/s{k:03d}.wav"
            write_wav(dst, a[int(s * SR):int(e * SR)])
            cands.append(dict(id=f"vm-{memo}-s{k:03d}", path=str(dst.relative_to(DATA)), category="vm_candidate",
                              lang="", reference="", source="voicememo", memo=memo, start=round(s, 2),
                              end=round(e, 2)))
            stats["speech"] += 1
            stats["speech_s"] += e - s
            k += 1
        # Non-speech gaps: no voiced frame (not even a click) for MIN_GAP plus margins.
        loud = regions([d > max(floor + GAP_DB, -66) for d in db], step)
        bounds = [[0, 0]] + loud + [[dur, dur]]
        g = 0
        for r0, r1 in zip(bounds, bounds[1:]):
            s, e = r0[1] + GAP_MARGIN, r1[0] - GAP_MARGIN
            if r0[1] == 0:
                s = 0.05
            if r1[0] == dur:
                e = dur - 0.05
            if e - s < MIN_GAP:
                continue
            e = min(e, s + MAX_GAP)
            dst = VM / f"gap/{memo}/g{g:03d}.wav"
            write_wav(dst, a[int(s * SR):int(e * SR)])
            cands.append(dict(id=f"vm-{memo}-g{g:03d}", path=str(dst.relative_to(DATA)), category="vm_gap_candidate",
                              lang="", reference="", source="voicememo", memo=memo, start=round(s, 2),
                              end=round(e, 2)))
            stats["gaps"] += 1
            stats["gap_s"] += e - s
            g += 1
    with open(VM / "candidates.jsonl", "w", encoding="utf-8") as f:
        for c in cands:
            f.write(json.dumps(c, ensure_ascii=False) + "\n")
    print(json.dumps({k: round(v, 1) if isinstance(v, float) else v for k, v in stats.items()}))


def norm(text):
    """Same normalization as Eval/report.py."""
    t = unicodedata.normalize("NFKC", text).lower().replace("’", "'")
    t = re.sub(r"[^\w\s']|_", " ", t)
    t = re.sub(r"(?<!\w)'|'(?!\w)", " ", t)
    return " ".join(t.split())


def wer(ref, hyp):
    r, h = ref.split(), hyp.split()
    if not r:
        return 0.0 if not h else 1.0
    prev = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        cur = [i] + [0] * len(h)
        for j in range(1, len(h) + 1):
            cur[j] = min(prev[j - 1] + (r[i - 1] != h[j - 1]), prev[j] + 1, cur[j - 1] + 1)
        prev = cur
    return prev[-1] / len(r)


def load_jsonl(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(l) for l in f if l.strip()]


def memo_languages(whisper):
    """Majority de/en language per memo from large-v3's detections."""
    votes = {}
    for r in whisper.values():
        if r["category"] == "vm_candidate" and r.get("language") in ("de", "en"):
            memo = r["id"].rsplit("-", 1)[0]
            votes.setdefault(memo, {}).setdefault(r["language"], 0)
            votes[memo][r["language"]] += r["audioSeconds"]
    return {m: max(v, key=v.get) for m, v in votes.items()}


def apple_input():
    """id, path, locale for apple_transcribe.swift. A speech segment uses its
    own detected language if that is de or en, otherwise the memo's."""
    cands = load_jsonl(VM / "candidates.jsonl")
    whisper = {r["id"]: r for r in load_jsonl(VM / "whisper.jsonl") if r["mode"] == "batch"}
    memo_lang = memo_languages(whisper)
    n = 0
    with open(VM / "apple_input.tsv", "w", encoding="utf-8") as f:
        for c in cands:
            w = whisper.get(c["id"], {})
            lang = w.get("language") if c["category"] == "vm_candidate" and w.get("language") in ("de", "en") \
                else memo_lang.get(c["memo"], "de")
            f.write(f"{c['id']}\t{c['path']}\t{LOCALES[lang]}\n")
            n += 1
    print(f"{n} clips, memo languages: " + json.dumps({l: list(memo_lang.values()).count(l) for l in ("de", "en")}))


LOCALES = {"de": "de-DE", "en": "en-US"}


def consensus():
    cands = {c["id"]: c for c in load_jsonl(VM / "candidates.jsonl")}
    whisper = {r["id"]: r for r in load_jsonl(VM / "whisper.jsonl") if r["mode"] == "batch"}
    apple = {r["id"]: r for r in load_jsonl(VM / "apple.jsonl")}
    review_path = VM / "review.tsv"
    corrections = {}
    if review_path.exists():
        for line in review_path.read_text(encoding="utf-8").splitlines()[1:]:
            cols = line.split("\t")
            if len(cols) >= 7 and cols[6].strip():
                corrections[cols[0]] = cols[6].strip()
    manifest, review = [], []
    counts = dict(consensus=0, reviewed=0, review=0, skipped=0, nonspeech=0, gap_rejected=0, no_hyp=0)
    for cid, c in cands.items():
        w, ap = whisper.get(cid), apple.get(cid)
        if ap is None or (w is None and c["category"] == "vm_candidate"):
            counts["no_hyp"] += 1
            continue
        at = ap["text"].strip()
        if c["category"] == "vm_gap_candidate":
            # Real non-speech only if Apple hears no words. (large-v3 is not
            # asked: inventing text over silence is what is being measured.)
            if not norm(at):
                manifest.append(dict(id=cid, path=c["path"], category="vm_nonspeech", lang="", reference="",
                                     source="voicememo:gap"))
                counts["nonspeech"] += 1
            else:
                counts["gap_rejected"] += 1
            continue
        wt = w["hypothesis"].strip()
        lang = ap.get("lang") or w.get("language") or ""
        if cid in corrections:
            if corrections[cid].upper() == "SKIP":
                counts["skipped"] += 1
                continue
            manifest.append(dict(id=cid, path=c["path"], category="vm_speech", lang=lang,
                                 reference=corrections[cid], source="voicememo:reviewed"))
            counts["reviewed"] += 1
            continue
        nw, na = norm(wt), norm(at)
        if nw and na and lang in ("de", "en") and wer(na, nw) <= AGREE_WER:
            manifest.append(dict(id=cid, path=c["path"], category="vm_speech", lang=lang, reference=wt,
                                 source="voicememo:consensus"))
            counts["consensus"] += 1
        elif not nw and not na:
            # Loud enough to look like speech, yet neither recognizer hears a
            # word: handling noise, music, rustling. Real-mic non-speech too.
            manifest.append(dict(id=cid, path=c["path"], category="vm_nonspeech", lang="", reference="",
                                 source="voicememo:loud"))
            counts["loud_nonspeech"] = counts.get("loud_nonspeech", 0) + 1
        else:
            review.append([cid, c["path"], lang, f"{wer(na, nw) if na else 1.0:.2f}", " ".join(wt.split()),
                           " ".join(at.split())])
            counts["review"] += 1
    review.sort(key=lambda r: float(r[3]))
    with open(VM / "manifest.jsonl", "w", encoding="utf-8") as f:
        for m in manifest:
            f.write(json.dumps(m, ensure_ascii=False) + "\n")
    # Keep corrections already typed into review.tsv.
    with open(review_path, "w", encoding="utf-8") as f:
        f.write("id\tpath\tlang\twer_between\tlarge_v3\tapple\tcorrected\n")
        for r in review:
            f.write("\t".join(r) + "\t" + corrections.get(r[0], "") + "\n")
    print(json.dumps(counts))


def review_manifest():
    """The unreviewed review.tsv rows as category vm_review, no reference.
    These are the hard utterances (quiet, distant, mumbled) the consensus set
    leaves out; a variant that empties one where baseline typed something is
    a potential false rejection."""
    rows = (VM / "review.tsv").read_text(encoding="utf-8").splitlines()[1:]
    with open(VM / "review-manifest.jsonl", "w", encoding="utf-8") as f:
        for line in rows:
            cid, path, lang = line.split("\t")[:3]
            f.write(json.dumps(dict(id=cid, path=path, category="vm_review", lang=lang, reference="",
                                    source="voicememo:review"), ensure_ascii=False) + "\n")
    print(f"{len(rows)} review segments")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    {"convert": convert, "segment": segment, "apple-input": apple_input, "consensus": consensus,
     "review-manifest": review_manifest}.get(cmd, lambda: sys.exit(__doc__))()

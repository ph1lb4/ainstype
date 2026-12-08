#!/usr/bin/env python3
"""Build the ainstype eval set into Eval/data/ (gitignored) and write Eval/manifest.jsonl.

Sources (downloaded once into Eval/data/downloads/, see Eval/README.md):
  * FLEURS de_de + en_us dev split (CC BY 4.0), 100 sentences per language
  * VoxPopuli de + en test split (CC0, European Parliament speeches), about
    130 utterances per language with an exact transcript. Fetched once with
    --fetch-voxpopuli, which reads only the first rows of the remote parquet
    files (about 200 MB per language) and needs pyarrow (see Eval/README.md)
  * ESC-50 (CC BY-NC 3.0, eval only, never committed): office/body noises
  * macOS `say` voices: German, English, mixed German/English, dictionary
    terms and short utterances
  * ffmpeg-generated silence and noise

Every clip gets a little room tone so nothing is digitally silent, like a real
microphone. Needs ffmpeg and macOS `say`. Run from the repository root:
    python3 -I Eval/build_dataset.py
"""
import csv
import io
import json
import os
import random
import subprocess
import sys
import tarfile
import zipfile
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path.cwd() / "Eval"
DATA = ROOT / "data"
DL = DATA / "downloads"
SR = 16000
rng = random.Random(20261208)


def seed(path):
    return zlib.crc32(str(path).encode()) % 99999 + 1


def ff(*args):
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *args], check=True)


def to_wav(src, dst, filters=None):
    dst.parent.mkdir(parents=True, exist_ok=True)
    args = ["-i", str(src)]
    if filters:
        args += ["-af", filters]
    ff(*args, "-ac", "1", "-ar", str(SR), "-c:a", "pcm_s16le", str(dst))


def mean_volume(src):
    out = subprocess.run(["ffmpeg", "-hide_banner", "-i", str(src), "-af", "volumedetect", "-f", "null", "-"],
                         capture_output=True, text=True).stderr
    return float(out.split("mean_volume:")[1].split("dB")[0])


def normalized(src, dst, target_db=-24.0):
    """Many FLEURS recordings peak below -45 dBFS. A dictation mic (with
    macOS input gain) never delivers speech that quiet, so bring every
    recording to a typical level first; quiet speech is covered by the
    -20 dB copies."""
    to_wav(src, dst, f"volume={target_db - mean_volume(src):.1f}dB")


def noise(dst, seconds, color, dbfs):
    """Stationary noise at roughly `dbfs` RMS."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    amp = 10 ** (dbfs / 20)
    if color == "silence":
        ff("-f", "lavfi", "-i", f"anullsrc=r={SR}:cl=mono", "-t", f"{seconds}", "-c:a", "pcm_s16le", str(dst))
    else:
        ff("-f", "lavfi", "-i", f"anoisesrc=r={SR}:color={color}:amplitude={amp * 1.7:.6f}:seed={seed(dst)}",
           "-t", f"{seconds}", "-ac", "1", "-c:a", "pcm_s16le", str(dst))


def with_room(src, dst, lead=0.3, tail=0.5, room_db=-62, gain_db=0.0, snr_noise=None):
    """Pad `src` with `lead`/`tail` seconds and mix in pink room tone at `room_db`
    (or pink noise `snr_noise` dB below the speech level)."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    room_amp = 10 ** (room_db / 20) * 1.7
    pad = (f"[0:a]aresample={SR},aformat=channel_layouts=mono,volume={gain_db}dB,"
           f"adelay={int(lead * 1000)},apad=pad_dur={tail}[s];")
    if snr_noise is not None:
        # Speech level: normalized FLEURS sits at -24 dBFS mean (incl. pauses).
        room_amp = 10 ** ((-24 + gain_db - snr_noise) / 20) * 1.7
    graph = pad + (f"anoisesrc=r={SR}:color=pink:amplitude={room_amp:.6f}:seed={seed(dst)}[n];"
                   "[s][n]amix=inputs=2:duration=first:normalize=0[out]")
    ff("-i", str(src), "-filter_complex", graph, "-map", "[out]", "-ac", "1", "-ar", str(SR),
       "-c:a", "pcm_s16le", str(dst))


manifest = []


def add(cid, path, category, lang, reference, source):
    manifest.append(dict(id=cid, path=str(path.relative_to(DATA)), category=category, lang=lang,
                         reference=reference, source=source))


jobs = []
later = []  # jobs that read another job's output


def job(fn, *a, **k):
    jobs.append((fn, a, k))


# ---------------------------------------------------------------- FLEURS
def fleurs(lang, code, count=100):
    tsv = DL / f"fleurs/data/{code}/dev.tsv"
    rows, seen = [], set()
    with open(tsv, encoding="utf-8") as f:
        for r in csv.reader(f, delimiter="\t", quoting=csv.QUOTE_NONE):
            if r[0] in seen:
                continue
            seen.add(r[0])
            rows.append(r)
    rng.shuffle(rows)
    rows = rows[:count]
    wanted = {r[1]: r for r in rows}
    raw = DATA / f"raw/fleurs/{code}"
    raw.mkdir(parents=True, exist_ok=True)
    with tarfile.open(DL / f"fleurs/data/{code}/audio/dev.tar.gz") as tar:
        for m in tar:
            name = os.path.basename(m.name)
            if name in wanted and not (raw / name).exists():
                (raw / name).write_bytes(tar.extractfile(m).read())
    for i, (fname, r) in enumerate(sorted(wanted.items())):
        cid = f"fleurs-{lang}-{r[0]}"
        dst = DATA / f"fleurs/{lang}/{r[0]}.wav"
        job(normalized, raw / fname, dst)
        add(cid, dst, lang, lang, r[2], "fleurs")
        # Augmented copies of every third sentence: quiet (far from the mic)
        # and noisy (10 dB SNR).
        if i % 3 == 0:
            q = DATA / f"fleurs_aug/{lang}/{r[0]}-quiet.wav"
            later.append((with_room, (dst, q, 0.3, 0.5, -62, -20.0), {}))  # 0.3, 0.5, -62, -20.0)
            add(cid + "-quiet", q, lang, lang, r[2], "fleurs_quiet")
            n = DATA / f"fleurs_aug/{lang}/{r[0]}-snr10.wav"
            later.append((with_room, (dst, n, 0.3, 0.5, -62, 0.0, 10), {}))  # 0.3, 0.5, -62, 0.0, 10)
            add(cid + "-snr10", n, lang, lang, r[2], "fleurs_snr10")


# ---------------------------------------------------------------- ESC-50
ESC_CLASSES = ["keyboard_typing", "mouse_click", "breathing", "coughing", "clock_tick", "door_wood_knock",
               "footsteps", "sneezing", "snoring", "clapping", "drinking_sipping", "brushing_teeth",
               "can_opening", "wind", "rain", "vacuum_cleaner", "washing_machine", "door_wood_creaks"]


def esc50(per_class=8):
    z = zipfile.ZipFile(DL / "esc50/esc50.zip")
    meta = list(csv.DictReader(io.TextIOWrapper(z.open("ESC-50-master/meta/esc50.csv"), encoding="utf-8")))
    raw = DATA / "raw/esc50"
    raw.mkdir(parents=True, exist_ok=True)
    for cls in ESC_CLASSES:
        files = sorted(m["filename"] for m in meta if m["category"] == cls)
        rng.shuffle(files)
        for k, fn in enumerate(files[:per_class]):
            src = raw / fn
            if not src.exists():
                src.write_bytes(z.read(f"ESC-50-master/audio/{fn}"))
            dst = DATA / f"esc50/{cls}/{fn}"
            # Half at original level, half 20 dB quieter (across the room).
            gain = 0.0 if k % 2 == 0 else -20.0
            job(with_room, src, dst, 0.2, 0.3, -62, gain)
            add(f"esc50-{fn[:-4]}", dst, "nonspeech", "", "", f"esc50:{cls}")


# ---------------------------------------------------------------- synthetic noise
def synthetic():
    for i, secs in enumerate([0.3, 0.5, 1.0, 2.0, 3.0, 5.0, 8.0, 12.0]):
        dst = DATA / f"synthetic/silence-{i}.wav"
        job(noise, dst, secs, "silence", 0)
        add(f"syn-silence-{i}", dst, "nonspeech", "", "", "synthetic:silence")
    n = 0
    for color in ["white", "pink", "brown"]:
        for db in [-60, -50, -40, -30]:
            for secs in [0.6, 2.5, 7.0]:
                dst = DATA / f"synthetic/{color}{db}-{n}.wav"
                job(noise, dst, secs, color, db)
                add(f"syn-{color}{db}-{n}", dst, "nonspeech", "", "", f"synthetic:{color}")
                n += 1


# ---------------------------------------------------------------- TTS
DE_VOICES = ["Anna", "Eddy (German (Germany))", "Flo (German (Germany))", "Sandy (German (Germany))",
             "Shelley (German (Germany))", "Reed (German (Germany))"]
EN_VOICES = ["Samantha", "Daniel", "Eddy (English (US))", "Flo (English (US))", "Sandy (English (UK))",
             "Reed (English (US))"]

DE_SENTENCES = [
    "Ich schicke dir die Unterlagen morgen früh per Mail.",
    "Kannst du bitte den Termin am Donnerstag auf vierzehn Uhr verschieben?",
    "Das Meeting hat länger gedauert, ich melde mich gleich bei dir.",
    "Wir sollten die Preise für das nächste Quartal noch einmal durchgehen.",
    "Bitte denk daran, die Rechnung bis Freitag zu bezahlen.",
    "Ich bin heute im Homeoffice und ab drei Uhr erreichbar.",
    "Die neue Version läuft deutlich stabiler als die alte.",
    "Hast du schon mit dem Kunden über das Angebot gesprochen?",
    "Morgen regnet es, also nehmen wir lieber die Bahn.",
    "Der Bericht ist fertig, du findest ihn im geteilten Ordner.",
    "Können wir das Gespräch auf nächste Woche verschieben?",
    "Ich habe die Änderungen übernommen und alles getestet.",
]
EN_SENTENCES = [
    "I will send you the documents tomorrow morning.",
    "Could you move the meeting on Thursday to two o'clock?",
    "The build failed again, let me check the logs first.",
    "Please review the pull request before lunch.",
    "Thanks for the quick reply, that helps a lot.",
    "Let's sync after the standup and decide on the release date.",
    "The new version is much more stable than the old one.",
    "Have you talked to the client about the proposal yet?",
    "I am working from home today and available after three.",
    "The report is done, you can find it in the shared folder.",
    "Can we push the call to next week?",
    "I merged the changes and ran all the tests.",
]
MIXED_SENTENCES = [
    "Kannst du den Pull Request reviewen, bevor wir deployen?",
    "Der Build auf GitHub ist rot, ich schau mir die Logs an.",
    "Ich hab das Feature Flag im Backend aktiviert.",
    "Das Onboarding braucht noch ein paar Screenshots für den App Store.",
    "Lass uns im Standup kurz über das Release sprechen.",
    "Der Bug tritt nur im Dark Mode auf, sonst passt alles.",
    "Ich mach noch einen Hotfix und dann ein neues Deployment.",
    "Das Meeting war ein guter Kickoff für das neue Projekt.",
    "Bitte update das Ticket, sobald der Fix live ist.",
    "Wir brauchen ein Follow-up mit dem Kunden wegen dem Scope.",
]
# Terms from Eval/dictionary.toml, used in context.
TERM_SENTENCES = [
    ("de", "Wir hosten die Datenbank jetzt auf Supabase."),
    ("de", "Das Frontend läuft auf Vercel und das Backend auf Kubernetes."),
    ("de", "Die App nutzt WhisperKit für die Spracherkennung."),
    ("de", "Ich lade den neuen Build gleich auf TestFlight hoch."),
    ("de", "Die Oberfläche ist komplett in SwiftUI geschrieben."),
    ("de", "Die Metriken schauen wir uns in Grafana an."),
    ("en", "We moved the database to Postgres on Supabase."),
    ("en", "The release is signed and shipped through Sparkle."),
    ("en", "Open the design in Figma and compare it with Xcode previews."),
    ("en", "Our cluster runs on Kubernetes with Grafana dashboards."),
    ("en", "The TestFlight build includes the new WhisperKit model."),
    ("en", "Deploy the preview to Vercel when the tests pass."),
]
SHORT = [("de", "Ja."), ("de", "Nein."), ("de", "Okay."), ("de", "Danke."), ("de", "Vielen Dank."),
         ("de", "Genau."), ("de", "Passt."), ("de", "Hallo."), ("en", "Thank you."), ("en", "Yes."),
         ("en", "No."), ("en", "Thanks."), ("en", "Okay."), ("en", "Sure."), ("en", "Bye.")]


def say(text, voice, dst, rate=None):
    dst.parent.mkdir(parents=True, exist_ok=True)
    aiff = dst.with_suffix(".aiff")
    cmd = ["say", "-v", voice, "-o", str(aiff)]
    if rate:
        cmd += ["-r", str(rate)]
    subprocess.run(cmd + [text], check=True)


def tts(cid, text, voice, category, lang, lead, tail, source, rate=None):
    raw = DATA / f"raw/tts/{cid}.aiff"
    dst = DATA / f"tts/{category}/{cid}.wav"

    room_db = -62 + rng.uniform(-4, 4)

    def make():
        if not raw.exists():
            say(text, voice, raw, rate)
        with_room(raw, dst, lead, tail, room_db)

    job(make)
    add(cid, dst, category, lang, text, source)


def tts_all():
    for i, s in enumerate(DE_SENTENCES):
        for j in range(2):
            tts(f"tts-de-{i}-{j}", s, DE_VOICES[(i + j * 3) % len(DE_VOICES)], "de", "de", 0.3, 0.6, "tts")
    for i, s in enumerate(EN_SENTENCES):
        for j in range(2):
            tts(f"tts-en-{i}-{j}", s, EN_VOICES[(i + j * 3) % len(EN_VOICES)], "en", "en", 0.3, 0.6, "tts")
    for i, s in enumerate(MIXED_SENTENCES):
        for j in range(3):
            tts(f"tts-mixed-{i}-{j}", s, DE_VOICES[(i + j * 2) % len(DE_VOICES)], "mixed", "de", 0.3, 0.6, "tts")
    for i, (lang, s) in enumerate(TERM_SENTENCES):
        voices = DE_VOICES if lang == "de" else EN_VOICES
        for j in range(2):
            tts(f"tts-terms-{i}-{j}", s, voices[(i + j) % len(voices)], "terms", lang, 0.3, 0.6, "tts")
    for i, (lang, s) in enumerate(SHORT):
        voices = DE_VOICES if lang == "de" else EN_VOICES
        for j in range(2):
            # Push-to-talk style: tight lead, 0.3-0.8 s tail.
            tts(f"tts-short-{i}-{j}", s, voices[(i + j * 2) % len(voices)], "short", lang,
                rng.uniform(0.1, 0.3), rng.uniform(0.3, 0.8), "tts")
    # Speech followed by a long silent tail (holding the key after speaking),
    # the case that produced a trailing "Thank you." in live mode.
    for i in range(24):
        lang = ["de", "en", "mixed"][i % 3]
        pool = {"de": DE_SENTENCES, "en": EN_SENTENCES, "mixed": MIXED_SENTENCES}[lang]
        voices = EN_VOICES if lang == "en" else DE_VOICES
        tts(f"tts-tail-{i}", pool[i % len(pool)], voices[i % len(voices)], lang, "en" if lang == "en" else "de",
            rng.uniform(0.5, 2.0), rng.uniform(3.0, 10.0), "tts_tail")


# ---------------------------------------------------------------- VoxPopuli
VOX_URL = "https://huggingface.co/datasets/facebook/voxpopuli/resolve/main/{lang}/{split}-00000-of-00001.parquet"
VOX_SCAN = 320  # rows read per language; the test files are shuffled across sessions


def fetch_voxpopuli(split="test", folder="voxpopuli"):
    """Stream the first VOX_SCAN rows of each parquet (no full download)."""
    import fsspec
    import pyarrow.parquet as pq
    for lang in ("de", "en"):
        out = DL / f"{folder}/{lang}"
        out.mkdir(parents=True, exist_ok=True)
        rows = []
        with fsspec.open(VOX_URL.format(lang=lang, split=split), "rb", block_size=1 << 20) as fh:
            pf = pq.ParquetFile(fh, pre_buffer=False, buffer_size=1 << 20)
            cols = ["audio_id", "audio", "raw_text", "normalized_text", "speaker_id", "is_gold_transcript"]
            for batch in pf.iter_batches(batch_size=40, row_groups=[0], columns=cols):
                for r in batch.to_pylist():
                    (out / f"{r['audio_id']}.wav").write_bytes(r["audio"]["bytes"])
                    rows.append([r["audio_id"], r["speaker_id"] or "", str(r["is_gold_transcript"]),
                                 r["raw_text"], r["normalized_text"]])
                if len(rows) >= VOX_SCAN:
                    break
        with open(out / "meta.tsv", "w", encoding="utf-8", newline="") as f:
            w = csv.writer(f, delimiter="\t", quoting=csv.QUOTE_MINIMAL)
            w.writerow(["audio_id", "speaker_id", "is_gold", "raw_text", "normalized_text"])
            w.writerows(rows)
        print(f"voxpopuli {lang}: {len(rows)} rows")


def _plain(text):
    return " ".join("".join(c if c.isalnum() or c.isspace() else " " for c in text.lower()).split())


def wav_seconds(path):
    """Duration of a RIFF WAV (any sample format, incl. float)."""
    import struct
    data = Path(path).read_bytes()
    pos, rate, block, frames = 12, 0, 0, 0
    while pos + 8 <= len(data):
        cid, size = data[pos:pos + 4], struct.unpack("<I", data[pos + 4:pos + 8])[0]
        if cid == b"fmt ":
            rate, block = struct.unpack("<I", data[pos + 12:pos + 16])[0], struct.unpack("<H", data[pos + 20:pos + 22])[0]
        elif cid == b"data":
            frames = min(size, len(data) - pos - 8) // block
        pos += 8 + size + (size & 1)
    return frames / rate if rate else 0.0


def voxpopuli(count=130, folder="voxpopuli", prefix="vox", source="voxpopuli"):
    """Only utterances whose raw transcript matches the normalized one word
    for word: VoxPopuli's raw_text sometimes misses words at the segment edges,
    and normalized_text spells out numbers. What is left has an exact,
    properly cased reference."""
    for lang in ("de", "en"):
        meta = DL / f"{folder}/{lang}/meta.tsv"
        with open(meta, encoding="utf-8", newline="") as f:
            rows = list(csv.DictReader(f, delimiter="\t"))
        picked, speakers = [], {}
        for r in rows:
            src = DL / f"{folder}/{lang}/{r['audio_id']}.wav"
            if r["is_gold"] != "True" or not r["raw_text"].strip() or _plain(r["raw_text"]) != _plain(r["normalized_text"]):
                continue
            if not 1.5 <= wav_seconds(src) <= 20:
                continue
            # At most 3 utterances per speaker, so a few MEPs do not dominate.
            if speakers.get(r["speaker_id"], 0) >= 3 and r["speaker_id"]:
                continue
            speakers[r["speaker_id"]] = speakers.get(r["speaker_id"], 0) + 1
            picked.append((r, src))
            if len(picked) >= count:
                break
        for r, src in picked:
            dst = DATA / f"{folder}/{lang}/{r['audio_id']}.wav"
            job(normalized, src, dst)
            add(f"{prefix}-{lang}-{r['audio_id']}", dst, f"vox_{lang}", lang, r["raw_text"].strip(), source)


def vox_confirm():
    """Fresh VoxPopuli draw from the validation split (no overlap with the
    test rows above), for confirming frozen settings once. Writes
    Eval/manifest-vox2.jsonl; categories stay vox_de / vox_en."""
    if "--fetch" in sys.argv:
        fetch_voxpopuli("validation", "voxpopuli2")
    voxpopuli(folder="voxpopuli2", prefix="vox2", source="voxpopuli2")
    with ThreadPoolExecutor(max_workers=os.cpu_count()) as ex:
        for f in [ex.submit(fn, *a, **k) for fn, a, k in jobs]:
            f.result()
    with open(ROOT / "manifest-vox2.jsonl", "w", encoding="utf-8") as f:
        for m in manifest:
            f.write(json.dumps(m, ensure_ascii=False) + "\n")
    print(f"{len(manifest)} confirmation clips")


def main():
    if "--fetch-voxpopuli" in sys.argv:
        fetch_voxpopuli()
        return
    if "--vox-confirm" in sys.argv:
        vox_confirm()
        return
    for p in [DL / "fleurs/data/de_de/audio/dev.tar.gz", DL / "fleurs/data/en_us/audio/dev.tar.gz",
              DL / "esc50/esc50.zip"]:
        if not p.exists():
            sys.exit(f"Missing download: {p} (see Eval/README.md)")
    fleurs("de", "de_de")
    fleurs("en", "en_us")
    esc50()
    synthetic()
    tts_all()
    if (DL / "voxpopuli/de/meta.tsv").exists() and (DL / "voxpopuli/en/meta.tsv").exists():
        voxpopuli()
    else:
        print("Skipping VoxPopuli (run with --fetch-voxpopuli first)")
    with ThreadPoolExecutor(max_workers=os.cpu_count()) as ex:
        for batch in (jobs, later):
            futures = [ex.submit(fn, *a, **k) for fn, a, k in batch]
            for f in futures:
                f.result()
    with open(ROOT / "manifest.jsonl", "w", encoding="utf-8") as f:
        for m in manifest:
            f.write(json.dumps(m, ensure_ascii=False) + "\n")
    cats = {}
    for m in manifest:
        cats[m["category"]] = cats.get(m["category"], 0) + 1
    print(f"{len(manifest)} clips:", cats)


if __name__ == "__main__":
    main()

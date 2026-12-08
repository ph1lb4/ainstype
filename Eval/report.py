#!/usr/bin/env python3
"""Aggregate ainstype-eval results and compare variants with paired bootstrap CIs.

    python3 -I Eval/report.py Eval/results/raw/run.jsonl [more.jsonl[:suffix] ...]
        [--split test|dev|all] [--base baseline] [--json Eval/results/summary.json]

A ":suffix" after a file name renames its variants (e.g. run-111.jsonl:@1.1.1)
so runs on different WhisperKit versions or models can be compared.
Only aggregates are printed or written; transcripts stay in the raw files.
"""
import argparse
import json
import math
import random
import re
import statistics
import sys
import unicodedata
from collections import defaultdict

CORE_SPEECH = {"de", "en", "mixed", "terms", "short", "user_de", "user_en", "user_mixed", "user_short"}
# Real speech: VoxPopuli (exact transcripts) and your voice memos (pseudo-references).
SPEECH = CORE_SPEECH | {"vox_de", "vox_en", "vm_speech"}
NONSPEECH = {"nonspeech", "user_nonspeech", "vm_nonspeech"}
WER_GROUPS = [("de", {"de", "user_de"}), ("en", {"en", "user_en"}), ("mixed", {"mixed", "user_mixed"}),
              ("terms", {"terms"}), ("all_speech", CORE_SPEECH - {"short", "user_short"}),
              ("vox_de", {"vox_de"}), ("vox_en", {"vox_en"}), ("vm_speech", {"vm_speech"})]


def fnv(text):
    h = 2166136261
    for b in text.encode():
        h ^= b
        h = (h * 16777619) & 0xFFFFFFFF
    return h


def fnv_split(cid):
    """Same as split(of:) in ainstype-eval. Voice memos split 50/50 by memo."""
    if cid.startswith("vm-"):
        return "dev" if fnv(cid.rsplit("-", 1)[0]) % 10 < 5 else "test"
    return "dev" if fnv(cid) % 10 < 4 else "test"


def norm(text):
    t = unicodedata.normalize("NFKC", text).lower()
    t = t.replace("’", "'")
    t = re.sub(r"[^\w\s']|_", " ", t)
    t = re.sub(r"(?<!\w)'|'(?!\w)", " ", t)
    return " ".join(t.split())


def edit_ops(ref, hyp):
    """(substitutions + deletions + insertions, insertions) via Levenshtein."""
    n, m = len(ref), len(hyp)
    prev = [(j, j) for j in range(m + 1)]  # (cost, insertions)
    for i in range(1, n + 1):
        cur = [(i, 0)] + [None] * m
        for j in range(1, m + 1):
            sub = prev[j - 1][0] + (ref[i - 1] != hyp[j - 1])
            dele = prev[j][0] + 1
            ins = cur[j - 1][0] + 1
            best = min(sub, dele, ins)
            if best == sub:
                cur[j] = (sub, prev[j - 1][1])
            elif best == dele:
                cur[j] = (dele, prev[j][1])
            else:
                cur[j] = (ins, cur[j - 1][1] + 1)
        prev = cur
    return prev[m]


def wilson(k, n, z=1.96):
    if n == 0:
        return (float("nan"),) * 3
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return p, max(0, c - h), min(1, c + h)


def pct(xs, q):
    if not xs:
        return float("nan")
    xs = sorted(xs)
    k = (len(xs) - 1) * q
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def bootstrap_diff(pairs, stat, iters=2000, seed=7):
    """pairs: list of (a, b) per clip; stat(list of items) -> value. CI of stat(b) - stat(a)."""
    rng = random.Random(seed)
    n = len(pairs)
    if n == 0:
        return float("nan"), float("nan"), float("nan")
    point = stat([p[1] for p in pairs]) - stat([p[0] for p in pairs])
    diffs = []
    for _ in range(iters):
        idx = [rng.randrange(n) for _ in range(n)]
        diffs.append(stat([pairs[i][1] for i in idx]) - stat([pairs[i][0] for i in idx]))
    diffs.sort()
    return point, diffs[int(0.025 * iters)], diffs[int(0.975 * iters) - 1]


def corpus_rate(items, key_err, key_len):
    tot = sum(i[key_len] for i in items)
    return sum(i[key_err] for i in items) / tot if tot else float("nan")


def enrich(r):
    ref, hyp = norm(r["reference"]), norm(r["hypothesis"])
    rw, hw = ref.split(), hyp.split()
    r["empty"] = not hyp
    r["words"] = len(rw)
    r["word_err"], r["word_ins"] = edit_ops(rw, hw) if rw else (len(hw), len(hw))
    rc, hc = ref.replace(" ", ""), hyp.replace(" ", "")
    r["chars"] = len(rc)
    r["char_err"], _ = edit_ops(list(rc), list(hc)) if len(rc) * len(hc) < 400000 else (abs(len(rc) - len(hc)), 0)
    r["hyp_chars"] = len(hc)
    r["exact"] = ref == hyp
    return r


def load(paths):
    rows = []
    for spec in paths:
        path, _, suffix = spec.partition(":")
        with open(path, encoding="utf-8") as f:
            for line in f:
                if line.strip():
                    r = json.loads(line)
                    r["variant"] += suffix
                    rows.append(enrich(r))
    return rows


def summarize(rows):
    s = {}
    non = [r for r in rows if r["category"] in NONSPEECH]
    if non:
        k = sum(not r["empty"] for r in non)
        p, lo, hi = wilson(k, len(non))
        minutes = sum(r["audioSeconds"] for r in non) / 60
        s["halluc"] = dict(n=len(non), k=k, rate=p, lo=lo, hi=hi,
                           chars_per_min=sum(r["hyp_chars"] for r in non) / minutes if minutes else 0)
    sp = [r for r in rows if r["category"] in SPEECH]
    if sp:
        k = sum(r["empty"] for r in sp)
        p, lo, hi = wilson(k, len(sp))
        s["false_reject"] = dict(n=len(sp), k=k, rate=p, lo=lo, hi=hi)
    short = [r for r in rows if r["category"] in ("short", "user_short")]
    if short:
        s["short"] = dict(n=len(short), nonempty=sum(not r["empty"] for r in short) / len(short),
                          exact=sum(r["exact"] for r in short) / len(short))
    for name, cats in WER_GROUPS:
        items = [r for r in rows if r["category"] in cats]
        if items:
            s[f"wer_{name}"] = dict(n=len(items), wer=corpus_rate(items, "word_err", "words"),
                                    cer=corpus_rate(items, "char_err", "chars"),
                                    ins=corpus_rate(items, "word_ins", "words"))
    terms = [r for r in rows if r["category"] == "terms"]
    if terms:
        hits = tot = 0
        for r in terms:
            for t in TERMS:
                if t.lower() in r["reference"].lower():
                    tot += 1
                    hits += t.lower() in r["hypothesis"].lower()
        s["term_acc"] = dict(n=tot, acc=hits / tot if tot else float("nan"))
    lat = [r["latencySeconds"] for r in rows if r["gatePassed"]]
    s["latency"] = dict(n=len(lat), p50=pct(lat, 0.5), p95=pct(lat, 0.95))
    for name, lo_s, hi_s in [("lt3s", 0, 3), ("3to10s", 3, 10), ("gt10s", 10, 1e9)]:
        l = [r["latencySeconds"] for r in rows if r["gatePassed"] and lo_s <= r["audioSeconds"] < hi_s]
        s["latency"][name] = dict(n=len(l), p50=pct(l, 0.5), p95=pct(l, 0.95))
    ft = [r["firstTextSeconds"] for r in rows if r.get("firstTextSeconds") is not None and r["category"] in SPEECH]
    if ft:
        s["first_text"] = dict(n=len(ft), p50=pct(ft, 0.5), p95=pct(ft, 0.95))
    s["fallback_segments"] = sum(r["fallbackSegments"] for r in rows)
    s["drops"] = {k: sum(r.get("dropReason") == k for r in rows) for k in ("polite", "credit", "rate")}
    return s


TERMS = []


def compare(base, other):
    """Paired deltas (other - base) with bootstrap CIs, on clips present in both."""
    b = {r["id"]: r for r in base}
    pairs = [(b[r["id"]], r) for r in other if r["id"] in b]
    out = {}
    non = [p for p in pairs if p[0]["category"] in NONSPEECH]
    out["halluc"] = bootstrap_diff(non, lambda xs: sum(not x["empty"] for x in xs) / len(xs))
    sp = [p for p in pairs if p[0]["category"] in SPEECH]
    out["false_reject"] = bootstrap_diff(sp, lambda xs: sum(x["empty"] for x in xs) / len(xs))
    for name, cats in WER_GROUPS:
        ps = [p for p in pairs if p[0]["category"] in cats]
        if ps:
            out[f"wer_{name}"] = bootstrap_diff(ps, lambda xs: corpus_rate(xs, "word_err", "words"))
            out[f"cer_{name}"] = bootstrap_diff(ps, lambda xs: corpus_rate(xs, "char_err", "chars"))
    lat = [p for p in pairs if p[0]["gatePassed"] and p[1]["gatePassed"]]
    out["latency_p50"] = bootstrap_diff(lat, lambda xs: pct([x["latencySeconds"] for x in xs], 0.5), iters=500)
    out["latency_p95"] = bootstrap_diff(lat, lambda xs: pct([x["latencySeconds"] for x in xs], 0.95), iters=500)
    worse = sum(1 for a, c in sp if c["word_err"] > a["word_err"])
    better = sum(1 for a, c in sp if c["word_err"] < a["word_err"])
    out["clips_worse"], out["clips_better"], out["clips_paired"] = worse, better, len(sp)
    return out


def f(x, pctv=True, d=1):
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return "n/a"
    return f"{x * 100:.{d}f}%" if pctv else f"{x:.{d}f}"


def ci(t, pctv=True, d=1):
    p, lo, hi = t
    if math.isnan(p):
        return "n/a"
    flag = "" if lo <= 0 <= hi else " *"
    if pctv:
        return f"{p * 100:+.{d}f} [{lo * 100:+.{d}f}, {hi * 100:+.{d}f}]{flag}"
    return f"{p * 1000:+.0f} ms [{lo * 1000:+.0f}, {hi * 1000:+.0f}]{flag}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+")
    ap.add_argument("--split", default="test")
    ap.add_argument("--base", default="baseline")
    ap.add_argument("--json")
    ap.add_argument("--dictionary", default="Eval/dictionary.toml")
    a = ap.parse_args()
    try:
        m = re.search(r"words\s*=\s*\[(.*?)\]", open(a.dictionary, encoding="utf-8").read(), re.S)
        TERMS.extend(re.findall(r'"([^"]+)"', m.group(1)) if m else [])
    except OSError:
        pass

    rows = load(a.files)
    if a.split != "all":
        rows = [r for r in rows if fnv_split(r["id"]) == a.split]
    groups = defaultdict(list)
    for r in rows:
        groups[(r["mode"], r["variant"])].append(r)

    result = {"split": a.split, "summary": {}, "compare": {}}
    for mode in sorted({k[0] for k in groups}):
        print(f"\n## {mode} ({a.split} split)\n")
        variants = [v for (m, v) in groups if m == mode]
        variants.sort(key=lambda v: (v != a.base, v))
        print("| metric | " + " | ".join(variants) + " |")
        print("|---|" + "---|" * len(variants))
        sums = {v: summarize(groups[(mode, v)]) for v in variants}
        result["summary"][mode] = sums

        def row(label, fn):
            vals = []
            for v in variants:
                try:
                    vals.append(fn(sums[v]))
                except KeyError:
                    vals.append("n/a")
            if any(v != "n/a" for v in vals):
                print(f"| {label} | " + " | ".join(vals) + " |")

        row("hallucination on non-speech", lambda s: f"{f(s['halluc']['rate'])} ({s['halluc']['k']}/{s['halluc']['n']}, CI {f(s['halluc']['lo'])}-{f(s['halluc']['hi'])})")
        row("hallucinated chars / min", lambda s: f(s["halluc"]["chars_per_min"], False))
        row("false rejection on speech", lambda s: f"{f(s['false_reject']['rate'])} ({s['false_reject']['k']}/{s['false_reject']['n']})")
        row("short utterances kept / exact", lambda s: f"{f(s['short']['nonempty'], d=0)} / {f(s['short']['exact'], d=0)} (n={s['short']['n']})")
        for name, _ in WER_GROUPS:
            row(f"WER {name}", lambda s, n=name: f"{f(s['wer_' + n]['wer'])} (n={s['wer_' + n]['n']})")
            row(f"CER {name}", lambda s, n=name: f(s["wer_" + n]["cer"]))
        row("insertions / ref word", lambda s: f(s["wer_all_speech"]["ins"]))
        row("dictionary term accuracy", lambda s: f"{f(s['term_acc']['acc'], d=0)} (n={s['term_acc']['n']})")
        row("latency p50 / p95", lambda s: f"{s['latency']['p50'] * 1000:.0f} / {s['latency']['p95'] * 1000:.0f} ms")
        for b in ["lt3s", "3to10s", "gt10s"]:
            row(f"latency p50 / p95 {b}", lambda s, b=b: f"{s['latency'][b]['p50'] * 1000:.0f} / {s['latency'][b]['p95'] * 1000:.0f} ms (n={s['latency'][b]['n']})")
        if mode == "live":
            row("first text p50 / p95", lambda s: f"{s['first_text']['p50']:.2f} / {s['first_text']['p95']:.2f} s")
        row("fallback segments", lambda s: str(s["fallback_segments"]))
        row("drops polite/credit/rate", lambda s: "/".join(str(s["drops"][k]) for k in ("polite", "credit", "rate")))

        if a.base in variants:
            for v in variants:
                if v == a.base:
                    continue
                c = compare(groups[(mode, a.base)], groups[(mode, v)])
                result["compare"][f"{mode}:{v}"] = c
                print(f"\n{v} minus {a.base} ({mode}), paired, 95% bootstrap CI (* = CI excludes 0):\n")
                print(f"- hallucination rate: {ci(c['halluc'])} pts")
                print(f"- false rejection: {ci(c['false_reject'])} pts")
                for name, _ in WER_GROUPS:
                    if f"wer_{name}" in c:
                        print(f"- WER {name}: {ci(c['wer_' + name])} pts, CER {ci(c['cer_' + name])} pts")
                print(f"- latency p50: {ci(c['latency_p50'], False)}, p95: {ci(c['latency_p95'], False)}")
                print(f"- speech clips worse / better / paired: {c['clips_worse']} / {c['clips_better']} / {c['clips_paired']}")
    if a.json:
        with open(a.json, "w", encoding="utf-8") as fh:
            json.dump(result, fh, indent=1, default=lambda o: None if isinstance(o, float) and math.isnan(o) else o)


if __name__ == "__main__":
    main()

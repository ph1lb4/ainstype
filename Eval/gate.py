#!/usr/bin/env python3
"""Ship gate: a candidate variant against baseline, per dataset and mode.

    python3 -I Eval/gate.py --candidate veto --repeat baseline-repeat \\
        main=Eval/results/raw/x.jsonl:test vm=Eval/data/voicememos/y.jsonl:test ... [--json out.json]

Each dataset is NAME=FILE[,FILE...][:SPLIT] (SPLIT dev|test|all, default all).
Only aggregates are printed. Criteria, all paired by clip:

- lost clips: speech (or vm_review) clips where baseline typed words (not
  just "*cough*") and the candidate typed nothing. None may come from a veto
  (dropReason set), and in total no more than a second baseline run loses
  against the first (fallback sampling noise).
- false rejection (share of speech clips with no text) <= baseline.
- short utterances kept == baseline.
- hallucination on non-speech: lower, and significantly lower (exact sign
  test on discordant clips, p < 0.05) when baseline is above 10%.
- WER/CER: per-clip worse/better counts, exact sign test must not show the
  candidate significantly worse (p < 0.05), and the upper bound of the
  bootstrap CI of the corpus WER and CER delta must stay within +0.3 pts or
  within the noise floor (a second baseline run), whichever is wider.
- latency: median of paired per-clip deltas (clips both decoded) <= +30 ms.

With --repeat, the same numbers for a second baseline run show the run-to-run
noise floor (temperature fallback samples with an unseeded generator).
"""
import argparse
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import report  # noqa: E402

SPEECH = report.SPEECH
NONSPEECH = report.NONSPEECH
REVIEW = {"vm_review"}
VETO_REASONS = {"nospeech", "credit", "annotation", "polite", "rate", "fallback"}


def is_non_word(text):
    t = text.strip()
    return bool(t) and (report_annotation(t) or any(c in t.lower() for c in ("untertitel", "amara.org", "subtitles by")))


def report_annotation(text):
    import re
    stripped = re.sub(r"\*[^*]*\*|\[[^\]]*\]|\([^)]*\)|♪", "", text)
    return stripped != text and not report.norm(stripped)


def binom_two_sided(k, n):
    """P(X <= min(k, n-k) or X >= max) for X ~ Bin(n, 0.5)."""
    if n == 0:
        return 1.0
    lo = min(k, n - k)
    p = sum(math.comb(n, i) for i in range(lo + 1)) / 2 ** n
    return min(1.0, 2 * p)


def ci_ok(w, c, noise):
    """Upper CI bounds of the WER and CER deltas within +0.3 pts, or within
    what a second baseline run shows (the noise floor), whichever is wider."""
    lim_w = lim_c = 0.003 + 1e-12
    if noise:
        lim_w = max(lim_w, noise["wer_delta"][2] + 1e-12)
        lim_c = max(lim_c, noise["cer_delta"][2] + 1e-12)
    return w[2] <= lim_w and c[2] <= lim_c


def median(xs):
    return report.pct(xs, 0.5) if xs else float("nan")


def evaluate(base, cand, noise=None):
    b = {r["id"]: r for r in base}
    pairs = [(b[r["id"]], r) for r in cand if r["id"] in b]
    out = {"n": len(pairs)}
    sp = [p for p in pairs if p[0]["category"] in SPEECH]
    rv = [p for p in pairs if p[0]["category"] in REVIEW]
    non = [p for p in pairs if p[0]["category"] in NONSPEECH]

    # Baseline text that is only a sound annotation ("*cough*") or a credit
    # has no words to lose; the review set has a few of those.
    def words(r):
        return not r["empty"] and not is_non_word(r["hypothesis"])
    lost = [p for p in sp + rv if words(p[0]) and p[1]["empty"]]
    gained = [p for p in sp + rv if p[0]["empty"] and not p[1]["empty"]]
    vetoed = [p for p in lost if p[1].get("dropReason") in VETO_REASONS]
    out["lost"] = dict(lost=len(lost), vetoed=len(vetoed), gained=len(gained), n=len(sp) + len(rv),
                       review_lost=sum(1 for p in lost if p[0]["category"] in REVIEW), review_n=len(rv),
                       noise=(noise or {}).get("lost", {}).get("lost"))
    out["lost"]["pass"] = len(vetoed) == 0 and len(lost) <= max(0, out["lost"]["noise"] or 0)
    if sp:
        fb = sum(p[0]["empty"] for p in sp)
        fc = sum(p[1]["empty"] for p in sp)
        out["false_reject"] = dict(base=fb / len(sp), cand=fc / len(sp), kb=fb, kc=fc, n=len(sp), **{"pass": fc <= fb})
        short = [p for p in sp if p[0]["category"] in ("short", "user_short")]
        if short:
            kb = sum(not p[0]["empty"] for p in short)
            kc = sum(not p[1]["empty"] for p in short)
            out["short"] = dict(base=kb, cand=kc, n=len(short), **{"pass": kc >= kb})
    if non:
        hb = sum(not p[0]["empty"] for p in non)
        hc = sum(not p[1]["empty"] for p in non)
        down = sum(1 for p in non if not p[0]["empty"] and p[1]["empty"])
        up = sum(1 for p in non if p[0]["empty"] and not p[1]["empty"])
        pval = binom_two_sided(up, up + down)
        need_sig = hb / len(non) > 0.10
        ok = hc < hb and (pval < 0.05 or not need_sig) if hb else hc == 0
        out["halluc"] = dict(base=hb / len(non), cand=hc / len(non), kb=hb, kc=hc, n=len(non), p=pval, **{"pass": ok})
    wer_groups = [(name, cats) for name, cats in report.WER_GROUPS]
    for name, cats in wer_groups:
        ps = [p for p in sp if p[0]["category"] in cats and p[0]["words"]]
        if not ps:
            continue
        worse = sum(1 for a, c in ps if c["word_err"] > a["word_err"])
        better = sum(1 for a, c in ps if c["word_err"] < a["word_err"])
        pval = binom_two_sided(worse, worse + better)
        sig_worse = worse > better and pval < 0.05
        w = report.bootstrap_diff(ps, lambda xs: report.corpus_rate(xs, "word_err", "words"))
        c = report.bootstrap_diff(ps, lambda xs: report.corpus_rate(xs, "char_err", "chars"))
        wb = report.corpus_rate([p[0] for p in ps], "word_err", "words")
        cb = report.corpus_rate([p[0] for p in ps], "char_err", "chars")
        out[f"wer_{name}"] = dict(
            n=len(ps), wer_base=wb, wer_cand=wb + w[0], wer_delta=w, cer_base=cb, cer_cand=cb + c[0], cer_delta=c,
            worse=worse, better=better, p=pval,
            ci_ok=ci_ok(w, c, (noise or {}).get(f"wer_{name}")),
            **{"pass": not sig_worse and ci_ok(w, c, (noise or {}).get(f"wer_{name}"))},
        )
    lat = [(a["latencySeconds"], c["latencySeconds"]) for a, c in pairs if a["gatePassed"] and c["gatePassed"]]
    if lat:
        deltas = [c - a for a, c in lat]
        out["latency"] = dict(
            n=len(lat), median_delta=median(deltas),
            p50_base=report.pct([a for a, _ in lat], 0.5), p50_cand=report.pct([c for _, c in lat], 0.5),
            p95_base=report.pct([a for a, _ in lat], 0.95), p95_cand=report.pct([c for _, c in lat], 0.95),
            **{"pass": median(deltas) <= 0.030},
        )
    out["pass"] = all(v["pass"] for v in out.values() if isinstance(v, dict) and "pass" in v)
    return out


def fmt_pct(x):
    return "n/a" if x is None or (isinstance(x, float) and math.isnan(x)) else f"{x * 100:.1f}%"


def lines(name, mode, res, label):
    yield f"\n### {name}, {mode}: {label} {'PASS' if res['pass'] else 'FAIL'} (n={res['n']})\n"
    yield "| criterion | baseline | candidate | detail | pass |"
    yield "|---|---|---|---|---|"
    ok = lambda d: "pass" if d["pass"] else "FAIL"  # noqa: E731
    L = res["lost"]
    review = f", review set {L['review_lost']}/{L['review_n']}" if L["review_n"] else ""
    noise = f", noise floor {L['noise']}" if L["noise"] is not None else ""
    yield (f"| speech clips emptied | - | {L['lost']} of {L['n']} | by a veto {L['vetoed']}, gained {L['gained']}"
           f"{review}{noise} | {ok(L)} |")
    if "false_reject" in res:
        d = res["false_reject"]
        yield f"| false rejection | {fmt_pct(d['base'])} ({d['kb']}/{d['n']}) | {fmt_pct(d['cand'])} ({d['kc']}/{d['n']}) | | {ok(d)} |"
    if "short" in res:
        d = res["short"]
        yield f"| short utterances kept | {d['base']}/{d['n']} | {d['cand']}/{d['n']} | | {ok(d)} |"
    if "halluc" in res:
        d = res["halluc"]
        yield (f"| hallucination on non-speech | {fmt_pct(d['base'])} ({d['kb']}/{d['n']}) | {fmt_pct(d['cand'])} "
               f"({d['kc']}/{d['n']}) | sign test p={d['p']:.2g} | {ok(d)} |")
    for k, d in res.items():
        if k.startswith("wer_"):
            w, c = d["wer_delta"], d["cer_delta"]
            yield (f"| WER / CER {k[4:]} | {fmt_pct(d['wer_base'])} / {fmt_pct(d['cer_base'])} | "
                   f"{fmt_pct(d['wer_cand'])} / {fmt_pct(d['cer_cand'])} | delta {w[0] * 100:+.2f} [{w[1] * 100:+.2f}, "
                   f"{w[2] * 100:+.2f}] / {c[0] * 100:+.2f} [{c[1] * 100:+.2f}, {c[2] * 100:+.2f}] pts, clips worse/better "
                   f"{d['worse']}/{d['better']} (p={d['p']:.2g}){'' if d['ci_ok'] else ', ci>0.3'} | {ok(d)} |")
    if "latency" in res:
        d = res["latency"]
        yield (f"| latency p50 / p95 | {d['p50_base'] * 1000:.0f} / {d['p95_base'] * 1000:.0f} ms | "
               f"{d['p50_cand'] * 1000:.0f} / {d['p95_cand'] * 1000:.0f} ms | median paired delta "
               f"{d['median_delta'] * 1000:+.0f} ms (n={d['n']}) | {ok(d)} |")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("datasets", nargs="+")
    ap.add_argument("--candidate", default="veto")
    ap.add_argument("--base", default="baseline")
    ap.add_argument("--repeat")
    ap.add_argument("--json")
    a = ap.parse_args()
    result = {}
    all_pass = True
    for spec in a.datasets:
        name, _, rest = spec.partition("=")
        files, _, split = rest.rpartition(":") if rest.rsplit(":", 1)[-1] in ("dev", "test", "all") else (rest, "", "all")
        rows = report.load(files.split(","))
        if split != "all":
            rows = [r for r in rows if report.fnv_split(r["id"]) == split]
        groups = defaultdict(list)
        for r in rows:
            groups[(r["mode"], r["variant"])].append(r)
        for mode in sorted({m for m, _ in groups}):
            base = groups.get((mode, a.base))
            cand = groups.get((mode, a.candidate))
            if not base or not cand:
                continue
            rep = evaluate(base, groups[(mode, a.repeat)]) if a.repeat and groups.get((mode, a.repeat)) else None
            res = evaluate(base, cand, rep)
            all_pass &= res["pass"]
            result[f"{name}:{mode}"] = res
            print("\n".join(lines(name, mode, res, f"{a.candidate} vs {a.base}")))
            if rep:
                result[f"{name}:{mode}:noise"] = rep
                print("\n".join(lines(name, mode, rep, f"noise floor, {a.repeat} vs {a.base}")))
    print(f"\nOverall: {'PASS' if all_pass else 'FAIL'}")
    if a.json:
        with open(a.json, "w", encoding="utf-8") as fh:
            json.dump(result, fh, indent=1, default=lambda o: None if isinstance(o, float) and math.isnan(o) else o)


if __name__ == "__main__":
    main()

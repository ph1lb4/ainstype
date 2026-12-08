
## batch (test split)

| metric | baseline | improved |
|---|---|---|
| hallucination on non-speech | 61.3% (68/111, CI 52.0%-69.8%) | 2.7% (3/111, CI 0.9%-7.6%) |
| hallucinated chars / min | 59.3 | 4.0 |
| false rejection on speech | 0.0% (0/294) | 0.3% (1/294) |
| short utterances kept / exact | 100% / 57% (n=14) | 93% / 57% (n=14) |
| WER de | 4.9% (n=115) | 4.7% (n=115) |
| CER de | 1.8% | 1.6% |
| WER en | 5.2% (n=125) | 5.1% (n=125) |
| CER en | 2.6% | 2.4% |
| WER mixed | 17.5% (n=24) | 17.1% (n=24) |
| CER mixed | 7.8% | 8.1% |
| WER terms | 17.8% (n=16) | 16.3% (n=16) |
| CER terms | 3.6% | 3.3% |
| WER all_speech | 5.9% (n=280) | 5.8% (n=280) |
| CER all_speech | 2.4% | 2.3% |
| insertions / ref word | 1.0% | 1.0% |
| dictionary term accuracy | 45% (n=22) | 50% (n=22) |
| latency p50 / p95 | 446 / 771 ms | 477 / 907 ms |
| latency p50 / p95 lt3s | 340 / 349 ms (n=20) | 340 / 355 ms (n=14) |
| latency p50 / p95 3to10s | 417 / 591 ms (n=243) | 434 / 612 ms (n=190) |
| latency p50 / p95 gt10s | 574 / 1160 ms (n=128) | 578 / 965 ms (n=128) |
| fallback segments | 20 | 12 |
| drops polite/credit/rate | 0/0/0 | 5/1/0 |

improved minus baseline (batch), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -58.6 [-67.6, -49.5] * pts
- false rejection: +0.3 [+0.0, +1.0] pts
- WER de: -0.1 [-0.7, +0.4] pts, CER -0.2 [-0.6, +0.2] pts
- WER en: -0.1 [-0.8, +0.5] pts, CER -0.2 [-0.8, +0.3] pts
- WER mixed: -0.4 [-1.8, +0.9] pts, CER +0.3 [-0.3, +1.0] pts
- WER terms: -1.6 [-4.8, +0.0] pts, CER -0.3 [-0.9, +0.0] pts
- WER all_speech: -0.2 [-0.6, +0.2] pts, CER -0.2 [-0.5, +0.1] pts
- latency p50: +3 ms [-3, +10], p95: +90 ms [-55, +184]
- speech clips worse / better / paired: 17 / 16 / 294

## live (test split)

| metric | baseline | improved |
|---|---|---|
| hallucination on non-speech | 66.7% (74/111, CI 57.5%-74.7%) | 4.5% (5/111, CI 1.9%-10.1%) |
| hallucinated chars / min | 93.6 | 5.5 |
| false rejection on speech | 0.0% (0/157) | 0.6% (1/157) |
| short utterances kept / exact | 100% / 57% (n=14) | 93% / 57% (n=14) |
| WER de | 4.8% (n=39) | 4.7% (n=39) |
| CER de | 2.0% | 1.9% |
| WER en | 6.1% (n=67) | 4.5% (n=67) |
| CER en | 3.7% | 2.3% |
| WER mixed | 22.1% (n=21) | 18.1% (n=21) |
| CER mixed | 11.5% | 8.6% |
| WER terms | 17.8% (n=16) | 16.3% (n=16) |
| CER terms | 3.6% | 3.3% |
| WER all_speech | 8.0% (n=143) | 6.6% (n=143) |
| CER all_speech | 3.8% | 2.8% |
| insertions / ref word | 2.0% | 0.9% |
| dictionary term accuracy | 45% (n=22) | 50% (n=22) |
| latency p50 / p95 | 407 / 800 ms | 428 / 870 ms |
| latency p50 / p95 lt3s | 341 / 371 ms (n=20) | 341 / 350 ms (n=14) |
| latency p50 / p95 3to10s | 408 / 801 ms (n=208) | 429 / 893 ms (n=156) |
| latency p50 / p95 gt10s | 441 / 772 ms (n=26) | 463 / 816 ms (n=26) |
| first text p50 / p95 | 5.74 / 10.64 s | 5.75 / 10.75 s |
| fallback segments | 0 | 0 |
| drops polite/credit/rate | 0/0/0 | 7/1/0 |

improved minus baseline (live), paired, 95% bootstrap CI (* = CI excludes 0):

- hallucination rate: -62.2 [-70.3, -53.2] * pts
- false rejection: +0.6 [+0.0, +1.9] pts
- WER de: -0.2 [-0.7, +0.3] pts, CER -0.0 [-0.3, +0.3] pts
- WER en: -1.6 [-3.4, -0.3] * pts, CER -1.5 [-3.1, -0.3] * pts
- WER mixed: -3.9 [-8.8, +0.0] pts, CER -2.9 [-7.2, +0.3] pts
- WER terms: -1.6 [-4.8, +0.0] pts, CER -0.3 [-0.9, +0.0] pts
- WER all_speech: -1.4 [-2.5, -0.5] * pts, CER -1.0 [-2.0, -0.3] * pts
- latency p50: +0 ms [-8, +10], p95: +30 ms [-33, +149]
- speech clips worse / better / paired: 4 / 16 / 157

# Camera and face recognition benchmarks

These measurements compare Gaze at `770a1ff` with the optimized camera and recognition code. The benchmark runs on generated data without opening a camera, reading an enrollment or attempting an unlock.

## Results

Median time per operation on this Apple silicon Mac, using Swift 6.4.4 and whole-module optimization. The last column shows the reduction in elapsed time. Some rows include work from other rows, so the savings cannot be added together.

| Stage | Before | After | Reduction |
|---|---:|---:|---:|
| 720p brightness, full-range bi-planar YUV | 2.275 µs | 0.730 µs | 67.9% |
| 720p brightness, BGRA | 4.939 µs | 3.040 µs | 38.5% |
| Select candidates from 2 faces | 168 ns | 57 ns | 66.1% |
| Select candidates from 12 faces | 1.105 µs | 0.400 µs | 63.8% |
| Estimate pose from two pupils and 12 nose points | 92 ns | 13 ns | 85.8% |
| Find one pupil from YUV pixels | 2.066 µs | 1.335 µs | 35.4% |
| Find one pupil from BGRA pixels | 2.801 µs | 1.818 µs | 35.1% |
| Convert a 112×112 BGRA crop to the RGB model tensor | 7.807 µs | 5.067 µs | 35.1% |
| Normalize a 512-value faceprint | 252 ns | 113 ns | 55.0% |
| Match against 16 indexed faceprints | 712 ns | 575 ns | 19.3% |
| Build the 16-print index and match once | 5.460 µs | 2.959 µs | 45.8% |
| Compute eye and mouth openness from Vision landmarks | 512 ns | 264 ns | 48.4% |
| Compute horizontal gaze from Vision landmarks | 593 ns | 406 ns | 31.6% |
| Align and embed a synthetic frame with the warm bundled model | 3.098 ms | 3.055 ms | Inconclusive |

The warm model measurements overlap. The five process medians ranged from 3.071 to 4.240 ms before and 3.002 to 3.108 ms after. This includes alignment, input preparation, Core ML prediction and output normalization. Vision landmark detection and model loading occur before timing. A live camera, different lighting and hardware load can all change results. The benchmark cannot establish recognition accuracy, frame rate, battery life or time to unlock.

## What changed

- Brightness sampling computes the sampling grid once. [Core Video row padding](https://developer.apple.com/library/archive/qa/qa1829/) affects the start of each row. Each BGRA pixel still occupies four bytes. A narrow padded fixture caught an incorrect brightness reading in the previous implementation.
- Two faces need one size comparison after filtering. Larger groups keep the three largest eligible faces in stable order. The first bounded-selection implementation took 169 ns for two faces. The separate two-face path brought that to 57 ns.
- Pose, eye, mouth and gaze measurements accumulate coordinates directly. Pupil detection keeps a count and horizontal sum per brightness level, including every pixel tied at the cutoff. This uses 2 KiB more temporary histogram storage on 64-bit systems.
- [Accelerate's interleaved-to-planar conversion](https://developer.apple.com/documentation/accelerate/functions-that-deinterleave-integer-interleaved-buffers) writes RGB float planes directly. A reusable alpha plane adds 12,544 bytes per 112×112 embedder compared with the old three byte planes. Tests compare the input tensor and masked rows bit for bit with scalar calculations.
- Faceprint validation reduces unsigned magnitude bits to check all values for infinity and NaN before computing the [sum of squares](https://developer.apple.com/documentation/accelerate/vdsp_svesq). Matching thresholds, identity support rules, model weights and liveness criteria remain unchanged.

## Reproduce

From the repository root, run the default CPU benchmarks, then opt into the Vision and Core ML stages. The latter requires the bundled model at `Resources/FaceEmbedding.mlmodelc`. The executable can be run again without recompiling.

```sh
Tests/Scripts/Performance/run.sh
.build/camera-benchmark/measure openness gaze embed
```

To build against a clean copy of the baseline, run the same script with `GAZE_SOURCE_ROOT` set to the other checkout's absolute path. The script places the executable and its optimized libraries in that checkout's `.build/camera-benchmark`. Use the same local model for both builds. The compiled model can be absent from a Git-only checkout.

Each operation warms up for one round, then reports the median of nine timed rounds in nanoseconds and a checksum. The table uses the median of five runs per build, alternating the order of the original and updated binaries. Face selection was rerun with the intermediate and final implementations. Checksums are smoke checks only. Run the camera and recognition regression tests to verify numerical and behavioral parity.

## Core ML inference follow-up

These measurements isolate the next change on an Apple M3. Both builds already include the camera, tensor and normalization improvements above. The baseline uses two sequential predictions on one aligned crop. The new enrollment path [copies the tensor](https://developer.apple.com/documentation/coreml/mlmultiarray/transfer(to:)), masks the copy and sends both inputs to [Core ML batch prediction](https://developer.apple.com/documentation/coreml/mlmodel/predictions(frombatch:)). The extra 112×112 RGB Float32 input takes 147 KiB per in-flight pair. No output is cached between samples.

### Embedding time

Seven alternating runs per build used `embed embedPair conditionalPair` with the local FaceEmbedding model. Each warm figure is the median of seven process medians. The first pair was timed once per process after the single-face benchmark had already warmed alignment and prediction.

| Operation | Sequential baseline | Updated | Change |
|---|---:|---:|---|
| Warm full face | 3.023 ms | 3.035 ms | Inconclusive |
| First enrollment pair after warm singles | 5.792 ms | 9.448 ms | 3.656 ms extra for verification |
| Subsequent enrollment pair | 5.573 ms | 4.228 ms | 24.1% less time |
| Conditional path when the predicate requests both views | 5.555 ms | 5.565 ms | Inconclusive |

A fresh rebuild produced one 7.409 ms conditional result. Five additional alternating runs of that case alone measured 6.014 → 6.135 ms, with ranges of 5.957–7.870 and 5.964–6.713 ms. The conditional path has no demonstrated performance gain.

The first pair after each model load runs both implementations and returns the sequential results. Any mismatch in either normalized vector's length, source or Float bit pattern disables batching for that load. A batch error or invalid result also switches to sequential inference. Unlock still evaluates the full face before deciding whether it needs the upper face. Model weights, precision, compute policy, match thresholds and liveness checks are unchanged.

A separate series ran only `embedPair` in 11 alternating runs per build. This includes first-use alignment costs after model warm-up. The first pair took 12.374 → 17.801 ms. **The first eight pairs together took 52.249 → 49.949 ms**, a 4.4% reduction in median time, and improved in all 11 comparisons. Subsequent pairs took 5.548 → 4.231 ms. This measures consecutive calls on one synthetic sample. Camera delays, pose changes, enrollment progress and model loading are outside these timings.

### Experiments

Eight seeded synthetic tensors and their masked versions provided 8,192 raw Float32 output values per configuration. A [compute-unit](https://developer.apple.com/documentation/coreml/mlcomputeunits) sweep measured the median of five warm rounds of 16 predictions. The default took 2.650 ms initially and 2.591 ms on a repeat. Every restricted configuration changed raw values and was rejected, regardless of speed.

| Compute policy | Default | Trial | Changed values |
|---|---:|---:|---:|
| CPU and Neural Engine | 2.650 ms | 2.037 ms | 8,131 |
| CPU and GPU | 2.650 ms | 6.824 ms | 8,167 |
| CPU only | 2.650 ms | 8.549 ms | 8,157 |

The following comparisons used 12 rounds in alternating order with prebuilt inputs, 32 singles or 16 pairs per round. Each option matched all 8,192 raw values in the pre-timing check. The [specialization strategy](https://developer.apple.com/documentation/coreml/mloptimizationhints-swift.struct/specializationstrategy-swift.enum) and other single-prediction alternatives showed small differences. Only the two-input batch was adopted.

| Prediction-only trial | Default | Trial |
|---|---:|---:|
| Reuse prediction options | 2.576 ms | 2.566 ms |
| Supply output backing | 2.576 ms | 2.520 ms |
| Infrequent reshape hint | 2.576 ms | 2.557 ms |
| Fast prediction specialization | 2.576 ms | 2.556 ms |
| One-input batch | 2.576 ms | 2.521 ms |
| Full and masked pair | 5.104 ms | 3.834 ms |

Two additional seven-run embedding comparisons included alignment and normalization. One-input batching took 3.043 → 3.008 ms. Reusing and clearing output storage took 3.071 → 3.036 ms, with two trials above 4 ms. Both had overlapping ranges with the original. Fast specialization also had a 1,175 ms model load versus 17 ms by default in one sweep, where compilation cache state may have differed.

### Verify locally

```sh
Tests/Scripts/Performance/run.sh embed embedPair conditionalPair
.build/camera-benchmark/measure embedPair
swift test --filter bundledEmbeddingPairsMatchSequentialVectorsAndDecisions
```

Use the same compiled model for both builds. The benchmark reports the batch mode when the diagnostic is available. The model test skips when the weights are absent. On this Mac the first pair returned the sequential reference and the next 15 used batching. The 16 synthetic crops matched across all 16,384 normalized values and 64 positive and negative score checks using identical and negated templates. These checks cover numerical parity on the tested inputs. They cannot establish population accuracy, false accept or reject rates, or parity for every later input or hardware configuration.

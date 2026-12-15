# What a green rocPyDecode test run does NOT tell you

Hand-written gap analysis, same style/effort level as rocAL's
`.claude/skills/rocal-validate/references/coverage-gaps.md`. Verified directly against the
CMake test registration and the test/source files on this checkout. Local-only doc - not
committed, not pushed.

## 0. How tests here actually run - this matters for reading any coverage number

Unlike rocAL/rocCV, rocPyDecode's tests are plain argparse CLI scripts
(`python3 some_test.py -i <media>` / `--media-dir <dir>`), not pytest. CMake's
`rocpyvideo_add_test` / `rocpyjpeg_add_test` (`videoDecode/tests/CMakeLists.txt`,
`jpegDecode/tests/CMakeLists.txt`) wrap each registered script with the exact CLI args it
needs. A script not named in one of those two files' `add_test` calls is simply never run
by `ctest`, full stop - there is no separate "pytest sweep" picking up the rest, and
`ctest` prints a clean `100% tests passed` either way because it only knows about the tests
it registered.

## 1. The capability-query API is only exercised for one codec, and only on the video side

`decoder.IsCodecSupported(device_id, codec_id, bit_depth)` (`pyRocVideoDecode/decoder.py:141-142`,
backed by `PyRocVideoDecoder::PyCodecSupported` in `roc_pyvideodecode.cpp:49`) is called from
exactly one test assertion:

```
tests/decoder_api_test.py:46:    assert video_decoder.IsCodecSupported(0, codec, video_demuxer.GetBitDepth())
```

- That is **one** codec/bit-depth pair - whatever `AMD_driving_virtual_20-H264.mp4`
  happens to be (H.264, 8-bit) - not a matrix. The repo's own docs
  (`docs/reference/rocPyDecode-codecs-and-hardware.rst`) list H.264, H.265, VP9, and AV1 as
  codecs the PyAV demuxer accepts, and explicitly say actual decode support, bit depths, and
  max dimensions depend on the GPU and rocDecode SDK - i.e. this is meant to be queried per
  codec/bit-depth/device, not asserted once and assumed to generalize.
- **rocJPEG has no equivalent API at all.** `pyRocJpegDecode/decoder.py`'s public surface
  (`initialize_hip`, `read`, `decode`, `set_output_image_format`) has nothing like
  `IsCodecSupported` - there is no capability query for JPEG, only "try to decode and see."

**Functionality coverage action item, deferred to the run/validate pass on purpose:** this
needs the live gfx950/MI350X device to answer, not just reading source. When you next run
this, call `IsCodecSupported(device_id, codec_id, bit_depth)` for every
{H.264, H.265, VP9, AV1} x {8-bit, 10-bit, 12-bit} combination against this device and
record the actual True/False matrix here, next to which of those combinations any test
(registered or not) actually exercises. Right now that matrix is empty.

## 2. Two real regression tests exist and are never run by anything

Read directly, both of these contain genuine numeric assertions (not just "didn't crash"):

- **`videoDecode/tests/decoder_rgb_dlpack_test.py`** - `test_geometry()` and
  `test_rgb_dlpack()` assert exact output dimensions, DLPack device tags, and
  crop/resize/YUV-plane-concatenation geometry (e.g. `assert packet.ext_buf[0].shape ==
  (75, 64)`, with a comment explaining why 75 and not 74). Has a proper
  `if __name__ == "__main__":` guard and takes `-i <input>`. **Not named anywhere in
  `videoDecode/tests/CMakeLists.txt`.**
- **`jpegDecode/tests/jpeg_tensor_test.py`** - asserts DLPack tensor and `to_numpy()` pixel
  data are byte-identical to each other and stay valid after the source decoder/image is
  deleted (`np.testing.assert_array_equal`, real pixel-level checks, the only ones in this
  whole repo - see item 4). **Not named anywhere in `jpegDecode/tests/CMakeLists.txt`.**

Both are run explicitly by `coverage/run_coverage.sh` (labeled `*_NOT_IN_CTEST` in its
output) precisely because leaving them out would mean the only pixel-correctness checks in
the entire JPEG path, and the only crop/resize geometry checks in the video path, never ran
at all under a plain `ctest`.

## 3. The compiled-in C++ self-tests are reachable but never called by anything

When `BUILD_TESTING=ON`, `videoDecode/CMakeLists.txt:174` compiles
`tests/roc_pydecode_test.cpp` directly into the `rocpydecode` pybind module (gated by
`ROCPYVIDEO_BUILD_TESTING`), which exposes three functions on the module itself:
`rocpydecode.TestAll_roc_pybuffer()`, `rocpydecode.Test_DLPack()`,
`rocpydecode.Test_CalculateRgbImageSize()` (`roc_pydecode.cpp:28-32,47-51`). These are
internal buffer/DLPack/geometry-helper unit tests, compiled in and importable - but nothing
in `videoDecode/tests/CMakeLists.txt`, nor any Python test file in this repo, ever calls
any of the three. They contribute zero coverage and zero pass/fail signal today despite
existing specifically to be tests.

## 4. Two more scripts exist, are correctly left unregistered, but are worth naming so the pixel-correctness gap is explicit

- **`videoDecode/tests/decoder_test.py`** - no `__main__` guard (executes at import time),
  no assertions anywhere - it calls API methods and relies on an uncaught exception to
  signal failure. A manual exercise script, not a test.
- **`videoDecode/tests/demuxer_test.py`** - has a `__main__` guard and a `test_all_apis()`
  function, but that function contains zero `assert` statements - it calls each demuxer
  method and prints "finished." Catches a crash, nothing else.

Net result for the **video** path: across every script in `videoDecode/tests/` (registered
or not), the only files with real numeric/geometric assertions are `decoder_api_test.py`
(frame count > 0, `IsCodecSupported` once, `GetFrameYuv`/`GetFrameSize` return-code checks -
not pixel data) and the unregistered `decoder_rgb_dlpack_test.py` (real geometry checks).
Nothing anywhere in this repo asserts that decoded **pixel values** are correct for video -
only for JPEG, and only in the unregistered `jpeg_tensor_test.py`.

## 5. `cmake/tests/test_missing_video_utils.py` is fine - noted so it isn't mistaken for a gap

This one configure-only regression (`rocpydecode_configure_missing_video_utils`) is
correctly registered, needs no GPU/SDK, and tests CMake's handling of a missing rocDecode
SDK. Working as intended; not part of either gap above.

## Bottom line for whoever reads the coverage numbers from `coverage/run_coverage.sh`

`run_coverage.sh` deliberately runs the two unregistered-but-real tests (item 2) in its
Python-coverage pass so this run's numbers are not understated by a CMake registration gap
that has nothing to do with code coverage. But a high % from that script still cannot tell
you pixel correctness was checked for video - only the C++ `decoder_rgb_dlpack_test.py`
geometry checks and the JPEG `jpeg_tensor_test.py` pixel checks do that, and neither is
part of the default `ctest` run. Read the pass/fail log, not just the coverage %, and treat
item 1's empty codec/bit-depth matrix as the actual functionality-coverage deliverable
still owed from the next run/validate pass.

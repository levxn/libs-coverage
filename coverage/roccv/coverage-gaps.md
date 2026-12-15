# What a green rocCV test run does NOT tell you

Hand-written gap analysis, same style/effort level as rocAL's
`.claude/skills/rocal-validate/references/coverage-gaps.md`. Verified directly against
the test sources on this checkout. Local-only doc - not committed, not pushed.

This exists because file-level coverage looks complete at a glance (every operator has
both a C++ test and a Python test), but file existence is not the same as correctness
checking, and the two layers check very different things.

## 1. File-level coverage is genuinely complete - this is not the gap

All 24 operators under `include/op_*.hpp` have both:
- a `tests/roccv/cpp/src/tests/operators/test_op_*.cpp`
- a `tests/roccv/python/test_op_*.py`

`tests/roccv/cpp/CMakeLists.txt` `GLOB_RECURSE`s every `.cpp` under `src/tests/` into its
own executable and `add_test`s it automatically (`tests/roccv/cpp/CMakeLists.txt:94-117`),
so none of the 38 C++ test files (25 operator tests + 13 core/plumbing tests below) can go
un-registered the way rocAL's `dataloader`/`dataloader_tf` tests can. There is no file-level
ORPHAN case here.

## 2. The real gap: the Python test suite does not check computed values, at all

Every `tests/roccv/python/test_op_*.py` file was read directly. Across all 25 operators,
the assertions fall into exactly two buckets, and **neither one compares the actual pixel
data the operator produced against anything**:

| Pattern | Operators | What it actually checks |
|---|---|---|
| `compare_tensors(output, output_golden)` | 21 of 25 | `output.shape()`, `.dtype()`, `.layout()`, `.device()` only - see `test_helpers.py:76-87`, whose own docstring says so explicitly: *"The underlying data of the tensors are not compared."* |
| bare `assert output.shape() == output_golden.shape()` | 4 of 25 (`gamma_contrast`, `histogram`, `remap`, `thresholding`) | shape only - weaker than the above, not even dtype/layout/device |

Confirmed with a repo-wide search: zero occurrences of `allclose`, `approx`, `np.testing`,
or `assert_array*` across any `test_op_*.py` file. `test_helpers.py` also defines
`compare_array()` (real elementwise diff against an expected array) and `opencv_helpers.py`
defines `compare_image()` / `compare_list()` (real-image comparison via OpenCV) - **both are
dead code from every operator test's point of view**: `compare_array` is called from zero
`test_op_*.py` files, and `opencv_helpers`, `load_image`, `compare_image`, `--data_dir` are
referenced from zero `test_op_*.py` files. Every Python test generates its input as a random
tensor (`test_helpers.generate_tensor`) and never touches a real image, despite the harness
for doing exactly that already existing and being unused.

So the large `pytest.mark.parametrize` matrices (e.g. `test_op_resize.py` parametrizes
device x dtype x interp x channels x samples x in_shape x out_shape = 648 cases) look like
heavy correctness coverage, but can only ever catch a crash or a shape/dtype mismatch - a
resize that silently computes the wrong pixel values on either device passes all 648 cases.
This is a sharper version of rocAL's `coverage-gaps.md` item 9 ("looks broader than it is"):
there it was one hardcoded case standing in for ~103; here it's hundreds of parametrized
cases standing in for zero numeric assertions.

## 3. The C++ side is where the real correctness checking lives, and it is solid

Read directly, every one of the 25 `tests/roccv/cpp/src/tests/operators/test_op_*.cpp`
files follows the pattern documented in `rocCV/CLAUDE.md` ("golden-model testing... compare
result byte-for-byte"):
- a hand-written reference implementation of the operator in plain C++ (e.g.
  `GoldenResize()` in `test_op_resize.cpp`)
- the real `roccv::<Operator>` invoked against both `eDeviceType::GPU` and
  `eDeviceType::CPU` explicitly (every file has a nonzero case count for both - verified by
  grep across all 25 files, counts range from 4 to 80 cases per device per operator)
- `CompareVectorsNear` / `CompareVectors` doing an actual elementwise numeric comparison

So: **the C++ suite is the one genuinely exercising and verifying both device paths per
operator. The Python suite, despite looking parallel to it, is not a second independent
check of correctness - it only confirms the Python bindings didn't crash and returned a
tensor of the right shape/dtype.** Anyone reading "C++ tests pass and Python tests pass" as
double-confirmation of correctness is reading more into the green Python run than it
supports.

## 4. 13 C++ tests have no Python equivalent - expected, stated explicitly rather than left implicit

`test_image.cpp`, `test_image_data.cpp`, `test_image_batch_data.cpp`,
`test_image_batch_var_shape.cpp`, `test_tensor.cpp`, `test_tensor_shape.cpp`,
`test_range_cast.cpp`, `test_saturate_cast.cpp`, `test_static_cast.cpp`, `test_swizzling.cpp`,
`test_default_allocator.cpp`, `test_mem_alignment.cpp`, `test_border_wrapper.cpp`,
`test_interpolation_wrapper.cpp`, `test_image_wrapper.cpp` test internal C++ machinery
(`include/core/`, `include/core/wrappers/`, `include/core/detail/`) that is not exposed to
the Python bindings at all - there is nothing for a Python test to call. Not a gap, but
worth stating rather than leaving a silent count mismatch (38 C++ files vs 25 Python files)
unexplained.

## 5. Functionality coverage: benchmarks exist but are out of scope here

`benchmarks/roccv_bench` + `benchmarks/config.json` are a real, already-working
performance-measurement harness. Per the correction earlier in this task (functionality
coverage only, not performance), this doc does not evaluate them - noted only so they are
not mistaken for a gap.

## Bottom line for whoever reads the coverage numbers from `coverage/run_coverage.sh`

A high line/branch % from `llvm-cov` on `libroccv.so` means the GPU and CPU kernel code
*ran* - via the Python test suite's 648-case-style matrices, or the C++ suite's smaller but
value-checked ones, `llvm-cov` cannot tell them apart. High code coverage here is not
evidence of correctness by itself; the C++ suite is what actually earns that claim per
operator, and the Python suite's pass/fail should be read as "bindings didn't crash,"
nothing stronger, until item 2 above is closed.

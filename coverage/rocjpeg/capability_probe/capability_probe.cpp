// Local-only functional-coverage tool for rocJPEG - not committed, not pushed.
//
// Probes rocJpegGetDecoderCaps() live on this box's real GPU/driver and writes
// the chroma-subsampling x output-format support matrix directly as a
// markdown "functional coverage" report (same role as rocPyDecode's
// codec_capability_matrix.py, which queries pyRocVideoDecode's
// IsCodecSupported() the same way - a live hardware/driver capability query,
// not a static list from documentation). This measures "what does the
// decoder actually claim support for right now, on this GPU" - a different
// pillar from the coverage.md code-coverage report, which measures "did this
// line execute".
//
// rocJPEG has no scripting-language bindings to query this from Python (unlike
// rocPyDecode), so this emits the markdown directly in C++ instead of via a
// separate Python formatter - simpler and avoids a fragile text<->Python
// parsing boundary for what is otherwise a very small, fixed-shape table.
//
// Modeled on samples/jpegDecodeCaps/jpegdecodecaps.cpp's own enum tables and
// RocJpegDecodeCaps field reads; unlike that sample (which prints a
// human-formatted capability sheet), this just emits the Markdown report
// generate_dashboard.py's compute_headline()/parse_markdown_report() expect
// (an "### Overall Summary" table with "Cells probed" / "Supported" / "Not
// supported" rows, mirroring codec_capability_matrix.py's exact wording).
//
// Usage:
//   capability_probe -o <out.md> [-d <device_id>]
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "hip/hip_runtime.h"
#include "rocjpeg/rocjpeg.h"

struct SubsamplingEntry {
    RocJpegChromaSubsampling subsampling;
    const char *name;
};

struct OutputFormatEntry {
    RocJpegOutputFormat format;
    const char *name;
};

static const SubsamplingEntry kSubsamplings[] = {
    {ROCJPEG_CSS_444, "4:4:4"}, {ROCJPEG_CSS_440, "4:4:0"}, {ROCJPEG_CSS_422, "4:2:2"},
    {ROCJPEG_CSS_420, "4:2:0"}, {ROCJPEG_CSS_411, "4:1:1"}, {ROCJPEG_CSS_400, "4:0:0"},
};

static const OutputFormatEntry kOutputFormats[] = {
    {ROCJPEG_OUTPUT_NATIVE, "NATIVE"},         {ROCJPEG_OUTPUT_YUV_PLANAR, "YUV_PLANAR"},
    {ROCJPEG_OUTPUT_Y, "Y"},                   {ROCJPEG_OUTPUT_RGB, "RGB"},
    {ROCJPEG_OUTPUT_RGB_PLANAR, "RGB_PLANAR"},
};

void WritePlaceholder(const std::string &out_path, const std::string &message) {
    std::ofstream f(out_path);
    f << "## rocJPEG Capability Matrix (live hardware/driver query)\n\n" << message << "\n";
}

int main(int argc, char **argv) {
    std::string out_path;
    int device_id = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-o") && i + 1 < argc) {
            out_path = argv[++i];
        } else if (!strcmp(argv[i], "-d") && i + 1 < argc) {
            device_id = atoi(argv[++i]);
        }
    }
    if (out_path.empty()) {
        std::cerr << "Usage: capability_probe -o <out.md> [-d <device_id>]" << std::endl;
        return 1;
    }

    int num_devices = 0;
    if (hipGetDeviceCount(&num_devices) != hipSuccess || num_devices < 1) {
        WritePlaceholder(out_path, "**No GPU device found - could not probe decoder capabilities.**");
        std::cerr << "WARNING: no GPU device found; wrote placeholder to " << out_path << std::endl;
        return 0;
    }
    hipDeviceProp_t hip_dev_prop;
    if (hipSetDevice(device_id) != hipSuccess || hipGetDeviceProperties(&hip_dev_prop, device_id) != hipSuccess) {
        WritePlaceholder(out_path, "**Failed to query device properties - could not probe decoder capabilities.**");
        std::cerr << "WARNING: hipGetDeviceProperties failed; wrote placeholder to " << out_path << std::endl;
        return 0;
    }

    RocJpegHandle handle = nullptr;
    RocJpegStatus status = rocJpegCreate(ROCJPEG_BACKEND_HARDWARE, device_id, &handle);
    if (status != ROCJPEG_STATUS_SUCCESS) {
        std::ostringstream msg;
        msg << "**rocJpegCreate failed on device " << device_id << " (" << hip_dev_prop.name
            << "): " << rocJpegGetErrorName(status) << ". No GPU/driver is reachable for this probe - "
            << "this is different from (and should not be silently conflated with) the decoder genuinely "
            << "reporting zero supported formats.**";
        WritePlaceholder(out_path, msg.str());
        if (handle != nullptr) {
            rocJpegDestroy(handle);
        }
        std::cerr << "WARNING: rocJpegCreate failed; wrote placeholder to " << out_path << std::endl;
        return 0;
    }

    RocJpegDecodeCaps caps = {};
    status = rocJpegGetDecoderCaps(handle, &caps);
    rocJpegDestroy(handle);
    if (status != ROCJPEG_STATUS_SUCCESS) {
        WritePlaceholder(out_path, "**rocJpegGetDecoderCaps failed - could not probe decoder capabilities.**");
        std::cerr << "WARNING: rocJpegGetDecoderCaps failed; wrote placeholder to " << out_path << std::endl;
        return 0;
    }

    // One cell per (chroma subsampling, output format) pair: "supported" here
    // means the decoder reports BOTH that input subsampling and that output
    // format as supported (RocJpegDecodeCaps doesn't report per-pair support -
    // subsampling_mask and output_format_mask are each independent bitmasks -
    // so a pair is only as supported as its weakest half; still a genuine,
    // live, per-cell probe of the real decoder, not a static table).
    struct Cell { const char *subsampling; const char *format; bool supported; };
    std::vector<Cell> cells;
    for (const auto &css : kSubsamplings) {
        bool css_ok = caps.is_supported && (caps.subsampling_mask & (1u << css.subsampling));
        for (const auto &fmt : kOutputFormats) {
            bool fmt_ok = caps.is_supported && (caps.output_format_mask & (1u << fmt.format));
            cells.push_back({css.name, fmt.name, css_ok && fmt_ok});
        }
    }

    int n_total = static_cast<int>(cells.size());
    int n_yes = 0;
    for (const auto &c : cells) {
        if (c.supported) n_yes++;
    }
    int n_no = n_total - n_yes;

    std::ostringstream md;
    md << "## rocJPEG Capability Matrix (live hardware/driver query)\n\n"
       << "Queried live via `rocJpegGetDecoderCaps()` against the actual VA-API/VCN hardware and driver "
       << "on this box (GPU device " << device_id << " - " << hip_dev_prop.name << " [" << hip_dev_prop.gcnArchName
       << "]) - not a static list from documentation. See "
       << "[`capability_probe.cpp`](../coverage/capability_probe/capability_probe.cpp).\n\n"
       << "### Overall Summary\n\n"
       << "| Metric | Value |\n"
       << "|:-------|------:|\n"
       << "| Cells probed (chroma subsampling x output format) | " << n_total << " |\n"
       << "| Supported | " << n_yes << " |\n"
       << "| Not supported | " << n_no << " |\n"
       << "| JPEG decode cores | " << caps.num_jpeg_cores << " |\n"
       << "| Min resolution (WxH) | " << caps.min_width << "x" << caps.min_height << " |\n"
       << "| Max resolution (WxH) | " << caps.max_width << "x" << caps.max_height << " |\n"
       << "| ROI (crop) decode | " << (caps.roi_decode ? (caps.hw_roi_decode ? "yes (hardware)" : "yes (software)") : "no") << " |\n\n"
       << "### Per-Subsampling / Output-Format Detail\n\n"
       << "| Chroma subsampling | NATIVE | YUV_PLANAR | Y | RGB | RGB_PLANAR |\n"
       << "|:--------------------|:------:|:----------:|:-:|:---:|:----------:|\n";

    for (const auto &css : kSubsamplings) {
        md << "| " << css.name << " |";
        for (const auto &fmt : kOutputFormats) {
            bool supported = false;
            for (const auto &c : cells) {
                if (!strcmp(c.subsampling, css.name) && !strcmp(c.format, fmt.name)) {
                    supported = c.supported;
                    break;
                }
            }
            md << " " << (supported ? "YES" : "no") << " |";
        }
        md << "\n";
    }
    md << "\n_YES/no reflects what the driver reports right now for this GPU; it can legitimately differ "
       << "across hardware generations or driver versions. A cell is only YES if the decoder reports "
       << "support for both that input chroma subsampling and that output format - RocJpegDecodeCaps "
       << "does not report per-pair support, so this is the finest granularity available from the API._\n";

    std::ofstream f(out_path);
    f << md.str();
    std::cout << "Wrote " << out_path << " (" << n_yes << " supported, " << n_no << " not supported out of "
              << n_total << ")" << std::endl;
    return 0;
}

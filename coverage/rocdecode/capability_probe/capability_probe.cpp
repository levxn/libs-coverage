// Local-only functional-coverage tool for rocDecode - not committed, not pushed.
//
// Probes rocDecGetDecoderCaps() live on this box's real GPU/driver and writes
// the codec x chroma-format x bit-depth support matrix directly as a
// markdown "functional coverage" report (same role as rocJPEG's
// coverage/capability_probe/capability_probe.cpp and rocPyDecode's
// codec_capability_matrix.py - a live hardware/driver capability query, not a
// static list from documentation). This measures "what does the decoder
// actually claim support for right now, on this GPU" - a different pillar
// from the coverage.md code-coverage report, which measures "did this line
// execute".
//
// Modeled on samples/videoDecodeCaps/videodecodecaps.cpp's own enum tables
// and RocdecDecodeCaps field reads; unlike that sample (which prints a
// human-formatted capability sheet merging bit-depth rows with identical
// caps), this emits the Markdown report gen_dashboard.py's
// compute_headline()/parse_markdown_report() expect directly - an
// "### Overall Summary" table with "Cells probed" / "Supported" / "Not
// supported" rows, plus one "### <Codec> capability detail" section per
// codec (a chroma-format x bit-depth YES/no grid), so the per-codec detail
// doesn't have to be squeezed into one unreadably-wide table.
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
#include "rocdecode/rocdecode.h"

struct CodecEntry {
    rocDecVideoCodec codec;
    const char *name;
};

struct ChromaEntry {
    rocDecVideoChromaFormat chroma;
    const char *name;
};

static const CodecEntry kCodecs[] = {
    {rocDecVideoCodec_MPEG1, "MPEG1"}, {rocDecVideoCodec_MPEG2, "MPEG2"},
    {rocDecVideoCodec_MPEG4, "MPEG4"}, {rocDecVideoCodec_AVC, "AVC/H.264"},
    {rocDecVideoCodec_HEVC, "HEVC/H.265"}, {rocDecVideoCodec_AV1, "AV1"},
    {rocDecVideoCodec_VP8, "VP8"}, {rocDecVideoCodec_VP9, "VP9"},
};

static const ChromaEntry kChromaFormats[] = {
    {rocDecVideoChromaFormat_Monochrome, "Monochrome"},
    {rocDecVideoChromaFormat_420, "4:2:0"},
    {rocDecVideoChromaFormat_422, "4:2:2"},
    {rocDecVideoChromaFormat_444, "4:4:4"},
};

static const uint32_t kBitDepths[] = {8, 10, 12};

void WritePlaceholder(const std::string &out_path, const std::string &message) {
    std::ofstream f(out_path);
    f << "## rocDecode Capability Matrix (live hardware/driver query)\n\n" << message << "\n";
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

    // One cell per (codec, chroma format, bit depth) triple - a direct,
    // per-combination rocDecGetDecoderCaps() query (unlike RocJpegDecodeCaps,
    // RocdecDecodeCaps IS queried per-combination already, so this is a
    // genuine per-cell probe, not a bitmask-intersection approximation).
    struct Cell {
        const char *codec;
        const char *chroma;
        uint32_t bit_depth;
        bool supported;
        uint8_t num_decoders;
        uint32_t min_width, min_height, max_width, max_height;
    };
    std::vector<Cell> cells;
    bool any_query_failed = false;
    for (const auto &codec : kCodecs) {
        for (const auto &chroma : kChromaFormats) {
            for (uint32_t bit_depth : kBitDepths) {
                RocdecDecodeCaps caps;
                memset(&caps, 0, sizeof(caps));
                caps.device_id = static_cast<uint8_t>(device_id);
                caps.codec_type = codec.codec;
                caps.chroma_format = chroma.chroma;
                caps.bit_depth_minus_8 = bit_depth - 8;
                rocDecStatus status = rocDecGetDecoderCaps(&caps);
                if (status != ROCDEC_SUCCESS) {
                    any_query_failed = true;
                    cells.push_back({codec.name, chroma.name, bit_depth, false, 0, 0, 0, 0, 0});
                    continue;
                }
                cells.push_back({codec.name, chroma.name, bit_depth, static_cast<bool>(caps.is_supported),
                                  caps.num_decoders, caps.min_width, caps.min_height, caps.max_width, caps.max_height});
            }
        }
    }

    if (any_query_failed && cells.empty()) {
        WritePlaceholder(out_path, "**rocDecGetDecoderCaps failed for every combination - could not probe decoder capabilities.**");
        std::cerr << "WARNING: rocDecGetDecoderCaps failed for every combination; wrote placeholder to " << out_path << std::endl;
        return 0;
    }

    int n_total = static_cast<int>(cells.size());
    int n_yes = 0;
    uint8_t max_decoders = 0;
    for (const auto &c : cells) {
        if (c.supported) {
            n_yes++;
            if (c.num_decoders > max_decoders) max_decoders = c.num_decoders;
        }
    }
    int n_no = n_total - n_yes;

    std::ostringstream md;
    md << "## rocDecode Capability Matrix (live hardware/driver query)\n\n"
       << "Queried live via `rocDecGetDecoderCaps()` against the actual VA-API/VCN hardware and driver "
       << "on this box (GPU device " << device_id << " - " << hip_dev_prop.name << " [" << hip_dev_prop.gcnArchName
       << "]) - not a static list from documentation. See "
       << "[`capability_probe.cpp`](../coverage/capability_probe/capability_probe.cpp).\n\n"
       << "### Overall Summary\n\n"
       << "| Metric | Value |\n"
       << "|:-------|------:|\n"
       << "| Cells probed (codec x chroma format x bit depth) | " << n_total << " |\n"
       << "| Supported | " << n_yes << " |\n"
       << "| Not supported | " << n_no << " |\n"
       << "| Codecs probed | " << (sizeof(kCodecs) / sizeof(kCodecs[0])) << " |\n"
       << "| Max decoder instances (across any supported combination) | " << static_cast<int>(max_decoders) << " |\n\n";

    for (const auto &codec : kCodecs) {
        md << "### " << codec.name << " capability detail\n\n"
           << "| Chroma format | 8-bit | 10-bit | 12-bit |\n"
           << "|:--------------|:-----:|:------:|:------:|\n";
        for (const auto &chroma : kChromaFormats) {
            md << "| " << chroma.name << " |";
            for (uint32_t bit_depth : kBitDepths) {
                bool supported = false;
                for (const auto &c : cells) {
                    if (!strcmp(c.codec, codec.name) && !strcmp(c.chroma, chroma.name) && c.bit_depth == bit_depth) {
                        supported = c.supported;
                        break;
                    }
                }
                md << " " << (supported ? "YES" : "no") << " |";
            }
            md << "\n";
        }
        md << "\n";
    }

    md << "_YES/no reflects what the driver reports right now for this GPU; it can legitimately differ "
       << "across hardware generations or driver versions (e.g. AV1 is not supported on gfx90a). "
       << "Each cell is its own direct `rocDecGetDecoderCaps()` query (device_id, codec_type, "
       << "chroma_format, bit_depth_minus_8), not a bitmask-intersection approximation._\n";

    std::ofstream f(out_path);
    f << md.str();
    std::cout << "Wrote " << out_path << " (" << n_yes << " supported, " << n_no << " not supported out of "
              << n_total << ")" << std::endl;
    return 0;
}

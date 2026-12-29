// fsd-radar.asi — Read-only GTA VI 1.0.2.1 vehicle radar + direct GPS reader + Win32 mouse bridge
// for Coil FSD (VISE).
// ZERO GPU/D3D12/DXGI/SwapChain/MinHook hooks, ZERO memory writes: completely safe with VISE's DX12
// wrapper, DLSS, XeSS, FSR, and Frame Generation 2x+.
//
// Attribution (MIT):
//   Chunked 4 KB pool reads, strict vehicle pool header checks, two-anchor >=0.25 s velocity
//   tracking (all_vehicles.h), and wrong-way route-projection bias (gps_line.h) are adapted from
//   EraSoftware/AutoDriveUnlocked — Copyright (c) 2026 Polaris, MIT License.
//   Optional Glass Car Screen bridge uses the free-to-use single-file plugins/car_screen.h
//   (VantageXV/glass-car-screen, TCP 127.0.0.1:47818, zero hooks, non-blocking worker thread).
//
// Feasibility note (pilot.h / car_inputs.h):
//   AutoDriveUnlocked's own-driver (pilot.h) requires car_inputs.h direct game-function control
//   writes and heavy continuous raycasting, so it is NOT ported into fsd-radar.asi.
//
// Emits:
//   * "fsd:radar" (10 Hz while driving): scalar gaps/speeds/blinkers + up to 16 closest nearby
//     vehicles in "cars":[[fwd,lat,hw,dir,lead,blk],...] (-4..65 m, ±10.5 m) for the mini-widget.
//   * "fsd:gps"   (10 Hz while driving, plus one inactive clear on vehicle exit): direct GPS
//     manager route curve ahead (~80 m, up to 24 ego-local [fwd,lat] points), nearest upcoming
//     turn instruction (type == 2), remaining distance, slot index, and destination coords.
//   * "fsd:mouse" (~30 Hz while panel is open): Win32 cursor pos & left button state for click/drag.
//   * Optional Glass Car Screen bridge (id "coil-fsd"): forwards state JSON at ~10 Hz when
//     connected and translates validated touchscreen commands back onto "fsd:cmd".

#ifndef FSD_RADAR_TEST_ONLY
#include "include/vise.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "car_screen.h"
#include <windows.h>
#endif

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstdarg>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

// Pure, host-independent math/pool/velocity helpers (unit-testable with -DFSD_RADAR_TEST_ONLY).
namespace radar_math {

inline bool supported_image(const char* build, std::size_t len, std::uint32_t timestamp,
                            std::uint64_t image_size) noexcept {
    constexpr std::uint32_t kExpectedCoffTimestamp = 0x6AF783D4u;
    constexpr std::uint64_t kOriginalSize = 0x0B06D000ull;
    constexpr std::uint64_t kTequilaNativeSize = 0x0B073000ull;
    const bool has_build = build != nullptr && len != 0;
    const bool build_matches = has_build && len == 7 && std::memcmp(build, "1.0.2.1", 7) == 0;

    // Tequila Native appends .pcdata and .pctext without moving the radar RVAs.
    // Require both identifiers for this layout, even if the host omits one.
    if (image_size == kTequilaNativeSize) {
        return build_matches && timestamp == kExpectedCoffTimestamp;
    }

    // Preserve the original partial-metadata rules for other hosts.
    return (has_build || timestamp != 0 || image_size != 0) &&
           (!has_build || build_matches) &&
           (timestamp == 0 || timestamp == kExpectedCoffTimestamp) &&
           (image_size == 0 || image_size == kOriginalSize);
}

constexpr std::uint32_t kVehiclePoolStride = 0x100u;
constexpr std::uint32_t kVehiclePoolMaxPlaces = 16384u;
constexpr std::uint32_t kVehiclePoolTakenMask = 0x1FFFFu;
constexpr std::size_t kPoolReadChunkBytes = 0x1000u;
constexpr double kSectorSizeM = 32.0;
constexpr float kWrongWayPenaltyM = 25.0f;
constexpr float kWrongWayCosThreshold = 0.35f;

struct RawPoolHeader {
    std::uintptr_t storage = 0;
    std::uint32_t stride = 0;
    std::uint32_t places = 0;
    std::uint32_t used = 0;
    std::uintptr_t flags = 0;
    std::uint32_t mask = 0;
};

inline bool finite3(const float v[3], float limit) noexcept {
    for (int i = 0; i < 3; ++i) {
        if (!std::isfinite(v[i]) || std::fabs(v[i]) > limit) return false;
    }
    return true;
}

inline bool validate_pool_header(const RawPoolHeader& h, bool strict_vehicle) noexcept {
    if (h.storage < 0x10000u || h.flags < 0x10000u || h.places == 0u || h.stride == 0u) return false;
    if (strict_vehicle) {
        // Matches GTA VI 1.0.2.1 vehicle pool layout (EraSoftware/AutoDriveUnlocked all_vehicles.h).
        if (h.stride != kVehiclePoolStride || h.mask != kVehiclePoolTakenMask || h.places > kVehiclePoolMaxPlaces) {
            return false;
        }
    } else {
        if (h.stride < 64u || h.stride > 32768u || h.places > 32768u) return false;
    }
    const std::uintptr_t max_addr = std::numeric_limits<std::uintptr_t>::max();
    if (static_cast<std::size_t>(h.places) > (max_addr - h.storage) / h.stride) return false;
    if (static_cast<std::size_t>(h.places) > (max_addr - h.flags) / sizeof(std::uint32_t)) return false;
    return true;
}

template <typename CopyFn>
inline std::size_t read_chunks(std::uintptr_t src_addr, std::uint8_t* dst, std::size_t total_bytes,
                               std::size_t chunk_bytes, CopyFn copy) noexcept {
    if (!dst || total_bytes == 0u || chunk_bytes == 0u) return 0u;
    const std::uintptr_t max_addr = std::numeric_limits<std::uintptr_t>::max();
    if (total_bytes > max_addr - src_addr) {
        std::memset(dst, 0, total_bytes);
        return 0u;
    }
    std::size_t ok_chunks = 0u;
    for (std::size_t off = 0u; off < total_bytes; off += chunk_bytes) {
        const std::size_t n = std::min(chunk_bytes, total_bytes - off);
        if (copy(src_addr + off, dst + off, n)) {
            ++ok_chunks;
        } else {
            std::memset(dst + off, 0, n);
        }
    }
    return ok_chunks;
}

inline bool unpack_sector_pos(const std::uint8_t raw16[16], float out[3]) noexcept {
    float p[3] = {};
    std::int16_t sector[2] = {};
    std::memcpy(p, raw16, sizeof(p));
    std::memcpy(sector, raw16 + 12u, sizeof(sector));
    const double wx = static_cast<double>(p[0]) + kSectorSizeM * static_cast<double>(sector[0]);
    const double wy = static_cast<double>(p[1]) + kSectorSizeM * static_cast<double>(sector[1]);
    const double wz = static_cast<double>(p[2]);
    if (!std::isfinite(wx) || !std::isfinite(wy) || !std::isfinite(wz)) return false;
    out[0] = static_cast<float>(wx);
    out[1] = static_cast<float>(wy);
    out[2] = static_cast<float>(wz);
    return finite3(out, 80000.0f);
}

inline bool read_basis_from_slot(const std::uint8_t* slot_bytes, std::size_t slot_len,
                                 std::size_t right_off, std::size_t fwd_off,
                                 float right2[2], float fwd2[2], float& out_fwd_slope) noexcept {
    if (!slot_bytes || right_off + 12u > slot_len || fwd_off + 12u > slot_len) return false;
    float r[3] = {}, f[3] = {};
    std::memcpy(r, slot_bytes + right_off, sizeof(r));
    std::memcpy(f, slot_bytes + fwd_off, sizeof(f));
    if (!finite3(r, 2.0f) || !finite3(f, 2.0f)) return false;
    const float rl = std::sqrt(r[0] * r[0] + r[1] * r[1]);
    const float fl = std::sqrt(f[0] * f[0] + f[1] * f[1]);
    if (rl < 0.05f || fl < 0.05f) return false;
    right2[0] = r[0] / rl;
    right2[1] = r[1] / rl;
    fwd2[0] = f[0] / fl;
    fwd2[1] = f[1] / fl;
    out_fwd_slope = std::clamp(f[2] / fl, -0.55f, 0.55f);
    return true;
}

inline bool read_fwd_from_slot(const std::uint8_t* slot_bytes, std::size_t slot_len,
                               std::size_t fwd_off, float fwd2[2]) noexcept {
    if (!slot_bytes || fwd_off + 12u > slot_len) return false;
    float f[3] = {};
    std::memcpy(f, slot_bytes + fwd_off, sizeof(f));
    if (!finite3(f, 2.0f)) return false;
    const float fl = std::sqrt(f[0] * f[0] + f[1] * f[1]);
    if (fl < 0.05f) return false;
    fwd2[0] = f[0] / fl;
    fwd2[1] = f[1] / fl;
    return true;
}

// Two-anchor >=0.25 s velocity tracker adapted from EraSoftware/AutoDriveUnlocked all_vehicles.h (MIT).
// Suppresses 10 Hz quantization noise and coarse far-entity step jitter while rejecting teleports/slot reuse.
struct VelocityTracker {
    static constexpr double kWindowSec = 0.25;
    static constexpr double kMaxStaleSec = 1.0;
    static constexpr double kMaxSpeedMps = 140.0;
    static constexpr double kTeleportSlackM = 3.0;

    struct Anchor {
        double at = -1e9;
        double x = 0.0;
        double y = 0.0;
    };

    Anchor older{};
    Anchor newer{};
    double vx = 0.0;
    double vy = 0.0;
    bool valid = false;

    void reset(double now, double x, double y) noexcept {
        older = Anchor{now, x, y};
        newer = older;
        vx = 0.0;
        vy = 0.0;
        valid = false;
    }

    bool update(double now, double x, double y, float& out_speed) noexcept {
        if (!std::isfinite(now) || !std::isfinite(x) || !std::isfinite(y)) {
            out_speed = -1.0f;
            valid = false;
            return false;
        }
        const double since = now - newer.at;
        if (since > kMaxStaleSec || since < 0.0 ||
            std::hypot(x - newer.x, y - newer.y) > kMaxSpeedMps * since + kTeleportSlackM) {
            reset(now, x, y);
            out_speed = -1.0f;
            return false;
        }
        if (since >= kWindowSec) {
            older = newer;
            newer = Anchor{now, x, y};
        }
        const double dt = now - older.at;
        if (dt < kWindowSec) {
            out_speed = -1.0f;
            valid = false;
            return false;
        }
        const double cvx = (x - older.x) / dt;
        const double cvy = (y - older.y) / dt;
        const double spd = std::hypot(cvx, cvy);
        if (!std::isfinite(spd) || spd < 0.0 || spd > kMaxSpeedMps) {
            reset(now, x, y);
            out_speed = -1.0f;
            return false;
        }
        vx = cvx;
        vy = cvy;
        valid = true;
        out_speed = static_cast<float>(spd);
        return true;
    }
};

struct Vec3 {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
};

// Projects car position onto a route polyline, preferring same-Z (<=6 m) and penalizing
// wrong-way segments (dot(fwd, seg) <= 0.35*|seg|) by +25 m (adapted from gps_line.h, MIT).
inline bool project_on_route(const std::vector<Vec3>& pts, const std::vector<float>& cum_s,
                             const Vec3& car, const float* my_fwd2,
                             float& out_s, float& out_off_m) noexcept {
    const std::size_t n = pts.size();
    if (n < 2u || cum_s.size() != n) return false;

    const bool has_fwd = my_fwd2 != nullptr && std::hypot(my_fwd2[0], my_fwd2[1]) > 0.05f;
    const float f_len = has_fwd ? std::hypot(my_fwd2[0], my_fwd2[1]) : 1.0f;
    const float fx = has_fwd ? (my_fwd2[0] / f_len) : 0.0f;
    const float fy = has_fwd ? (my_fwd2[1] / f_len) : 0.0f;

    float best_score_z = std::numeric_limits<float>::infinity();
    float best_off_z = 0.0f;
    float best_s_z = 0.0f;
    float best_score_any = std::numeric_limits<float>::infinity();
    float best_off_any = 0.0f;
    float best_s_any = 0.0f;

    for (std::size_t i = 0; i + 1u < n; ++i) {
        const Vec3& a = pts[i];
        const Vec3& b = pts[i + 1u];
        const float ex = b.x - a.x;
        const float ey = b.y - a.y;
        const float len2 = ex * ex + ey * ey;
        float t = len2 > 1e-6f ? ((car.x - a.x) * ex + (car.y - a.y) * ey) / len2 : 0.0f;
        t = std::clamp(t, 0.0f, 1.0f);
        const float px = a.x + ex * t;
        const float py = a.y + ey * t;
        const float pz = a.z + (b.z - a.z) * t;
        const float off = std::hypot(px - car.x, py - car.y);
        float score = off;
        if (has_fwd && len2 > 1e-4f) {
            const float seg_len = std::sqrt(len2);
            const bool wrong_way = (fx * ex + fy * ey) <= kWrongWayCosThreshold * seg_len;
            if (wrong_way) score += kWrongWayPenaltyM;
        }
        const float seg_s = cum_s[i] + (cum_s[i + 1u] - cum_s[i]) * t;
        if (score < best_score_any) {
            best_score_any = score;
            best_off_any = off;
            best_s_any = seg_s;
        }
        if (std::fabs(pz - car.z) <= 6.0f && score < best_score_z) {
            best_score_z = score;
            best_off_z = off;
            best_s_z = seg_s;
        }
    }

    if (std::isfinite(best_score_z)) {
        out_s = best_s_z;
        out_off_m = best_off_z;
    } else {
        out_s = best_s_any;
        out_off_m = best_off_any;
    }
    return true;
}

inline bool json_skip_ws(const std::string& s, std::size_t& pos) noexcept {
    while (pos < s.size() && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\r' || s[pos] == '\n')) ++pos;
    return pos < s.size();
}

inline bool json_find_value(const std::string& obj, const char* key, std::size_t& out_pos) noexcept {
    const std::string needle = std::string("\"") + key + "\"";
    std::size_t p = 0u;
    while ((p = obj.find(needle, p)) != std::string::npos) {
        std::size_t q = p + needle.size();
        if (!json_skip_ws(obj, q) || obj[q] != ':') {
            p += needle.size();
            continue;
        }
        ++q;
        if (!json_skip_ws(obj, q)) return false;
        out_pos = q;
        return true;
    }
    return false;
}

inline bool json_parse_string(const std::string& obj, const char* key, std::string& out) noexcept {
    std::size_t q = 0u;
    if (!json_find_value(obj, key, q) || obj[q] != '"') return false;
    ++q;
    out.clear();
    while (q < obj.size()) {
        const char c = obj[q++];
        if (c == '\\') {
            if (q >= obj.size()) return false;
            out.push_back(obj[q++]);
            continue;
        }
        if (c == '"') return true;
        if (static_cast<unsigned char>(c) < 0x20u) return false;
        out.push_back(c);
        if (out.size() > 64u) return false;
    }
    return false;
}

inline bool json_parse_bool(const std::string& obj, const char* key, bool& out) noexcept {
    std::size_t q = 0u;
    if (!json_find_value(obj, key, q)) return false;
    if (obj.compare(q, 4u, "true") == 0) {
        const std::size_t e = q + 4u;
        if (e < obj.size() && std::isalnum(static_cast<unsigned char>(obj[e]))) return false;
        out = true;
        return true;
    }
    if (obj.compare(q, 5u, "false") == 0) {
        const std::size_t e = q + 5u;
        if (e < obj.size() && std::isalnum(static_cast<unsigned char>(obj[e]))) return false;
        out = false;
        return true;
    }
    return false;
}

inline bool json_parse_number(const std::string& obj, const char* key, double& out) noexcept {
    std::size_t q = 0u;
    if (!json_find_value(obj, key, q)) return false;
    const char* start = obj.c_str() + q;
    char* end = nullptr;
    const double v = std::strtod(start, &end);
    if (end == start || !std::isfinite(v)) return false;
    if (*end != '\0' && *end != ',' && *end != '}' && *end != ' ' && *end != '\t' && *end != '\r' && *end != '\n') {
        return false;
    }
    out = v;
    return true;
}

// Translates a validated Glass Car Screen JSON line ({"op":"told","data":{...}} or raw {"cmd":...})
// into a Coil FSD "fsd:cmd" JSON payload. Returns false for unknown/malformed/out-of-range lines.
inline bool translate_gcs_cmd(const std::string& line, std::string& out_cmd, bool& out_want_sync) noexcept {
    out_cmd.clear();
    out_want_sync = false;
    if (line.empty() || line.size() > 4096u) return false;

    std::string op;
    std::size_t payload_start = 0u;
    std::size_t payload_len = line.size();
    if (json_parse_string(line, "op", op)) {
        if (op != "told") return false;
        std::size_t data_pos = 0u;
        if (!json_find_value(line, "data", data_pos) || line[data_pos] != '{') return false;
        payload_start = data_pos;
        payload_len = line.size() - data_pos;
    }
    const std::string data = line.substr(payload_start, payload_len);
    std::string cmd;
    if (!json_parse_string(data, "cmd", cmd)) return false;

    if (cmd == "toggle" || cmd == "engage") {
        out_cmd = "{\"cmd\":\"engage\"}";
        return true;
    }
    if (cmd == "sync") {
        out_cmd = "{\"cmd\":\"sync\"}";
        out_want_sync = true;
        return true;
    }
    if (cmd == "mode" || cmd == "set_mode") {
        double mv = 0.0;
        if (!json_parse_number(data, "mode", mv) && !json_parse_number(data, "val", mv)) return false;
        const int mode = static_cast<int>(std::llround(mv));
        if (std::fabs(mv - static_cast<double>(mode)) > 1e-4 || mode < 1 || mode > 4) return false;
        char buf[64] = {};
        std::snprintf(buf, sizeof(buf), "{\"cmd\":\"set_mode\",\"mode\":%d}", mode);
        out_cmd = buf;
        return true;
    }
    if (cmd == "overtake" || cmd == "antidrift" || cmd == "blinkers") {
        bool bv = false;
        if (!json_parse_bool(data, "val", bv) && !json_parse_bool(data, "on", bv)) return false;
        out_cmd = "{\"cmd\":\"set_bool\",\"key\":\"" + cmd + "\",\"val\":" + (bv ? "true" : "false") + "}";
        return true;
    }
    if (cmd == "set_bool") {
        std::string key;
        bool bv = false;
        if (!json_parse_string(data, "key", key)) return false;
        if (key != "overtake" && key != "antidrift" && key != "blinkers") return false;
        if (!json_parse_bool(data, "val", bv) && !json_parse_bool(data, "on", bv)) return false;
        out_cmd = "{\"cmd\":\"set_bool\",\"key\":\"" + key + "\",\"val\":" + (bv ? "true" : "false") + "}";
        return true;
    }
    if (cmd == "heli_alt" || cmd == "set_heli_alt") {
        double av = 0.0;
        if (!json_parse_number(data, "val", av)) return false;
        const int alt = std::clamp(static_cast<int>(std::llround(av)), 30, 350);
        char buf[64] = {};
        std::snprintf(buf, sizeof(buf), "{\"cmd\":\"set_heli_alt\",\"val\":%d}", alt);
        out_cmd = buf;
        return true;
    }
    return false;
}

inline bool is_single_line_json_obj(const std::string& s, std::size_t max_len) noexcept {
    if (s.size() < 2u || s.size() > max_len || s.front() != '{' || s.back() != '}') return false;
    return s.find('\n') == std::string::npos && s.find('\r') == std::string::npos;
}

} // namespace radar_math

#ifndef FSD_RADAR_TEST_ONLY

namespace {

// Verified GTA VI 1.0.2.1 vehicle/entity/ped offsets (corroborated by ViceX, GotTwoApples, FasterMP, VI-CopBlips).
constexpr std::uint32_t kVehiclePoolRva = 0xABBE8C8u;
constexpr std::uint32_t kPedPoolRva = 0x0ABB6918u;
constexpr std::uint32_t kCurrentVehicleRva = 0xAB760C8u;
constexpr std::size_t kMaxVisPeds = 14u;
constexpr float kPedMinFwdM = -3.0f;
constexpr float kPedMaxFwdM = 42.0f;
constexpr float kPedMaxAbsLatM = 11.5f;
constexpr std::uint32_t kScriptHandleRva = 0x2A6520u;
constexpr std::uint8_t kScriptHandlePrologue[16] = {
    0x41, 0x56, 0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x38, 0xC5, 0xF8, 0x57, 0xC0, 0x48, 0x89, 0xD6};

constexpr std::uint32_t kEntityRightOff = 0x40u;
constexpr std::uint32_t kEntityForwardOff = 0x50u;
constexpr std::uint32_t kEntityPositionOff = 0x70u;
constexpr std::uint32_t kEntityIdOff = 0x9Cu;

// Verified GTA VI 1.0.2.1 GPS manager layout (corroborated by gta6-gps-hud & x3GPS).
constexpr std::uint32_t kGpsMgrPtrRva = 0x7BC7E88u;
constexpr std::uint32_t kGpsManagerRva = 0x7457D40u;
constexpr std::uint32_t kGpsSlotsOff = 0x30u;
constexpr std::uint32_t kGpsSlotSize = 0x2FB90u;
constexpr std::uint32_t kGpsCountOff = 0x10u;
constexpr std::uint32_t kGpsInstrCapOff = 0x80u;
constexpr std::uint32_t kGpsInstrLiveOff = 0x84u;
constexpr std::uint32_t kGpsInstrPtrOff = 0x88u;
constexpr std::uint32_t kGpsPointsOff = 0xA0u;
constexpr std::uint32_t kGpsKindOff = 0x2F990u;
constexpr std::uint32_t kGpsLengthOff = 0x2FA78u;
constexpr std::uint8_t kGpsThroughPoints = 3u; // Race course through-points; skip for slot 1.
constexpr std::uint32_t kGpsMaxPoints = 2559u;
constexpr std::uint32_t kGpsMaxInstr = 64u;
constexpr int kGpsWaypointSlot = 0;
constexpr int kGpsMissionSlot = 1;
// Slot 2 is RydeMe and intentionally ignored.

// Verified GTA VI 1.0.2.1 GPS pending-route native (corroborated by natives.1.0.2.1.json & x3GPS).
constexpr std::uint64_t kIsPendingRouteInGpsSlotNative = 0x985F76BAEAD4B959ull;

constexpr float kGpsLookaheadM = 80.0f;
constexpr float kGpsAheadTargetM = 480.0f;
constexpr float kGpsTurnWindowM = 15.0f;
constexpr float kGpsSharpScanM = 150.0f;
constexpr float kGpsSharpMinDeg = 30.0f;
constexpr std::size_t kGpsMaxOutPts = 24u;
constexpr float kGpsWaypointMaxOffM = 250.0f;
constexpr float kGpsMissionMaxOffM = 120.0f;
constexpr int kGpsMaxTearHoldTicks = 3;

// Verified GTA VI 1.0.2.1 road-lane natives (natives.1.0.2.1.json & x3GPS).
constexpr std::uint64_t kGetNthClosestVehNodeIdWithHeadingNative = 0x58088992BEEB1557ull;
constexpr std::uint64_t kGetVehNodePosNative = 0xDB211E0471728D00ull;
constexpr float kRoadProbeMinIntervalSec = 0.25f; // ~4 Hz lane/offset query, 10 Hz event

// Verified GTA VI 1.0.2.1 VEHICLE::_GET_LIGHTS_STATE hash & indicator channel hashes.
constexpr std::uint64_t kGetLightsStateNative = 0x67AB7A0838693A63ull;
constexpr std::uint32_t kLightIndicatorLeft = 0xE91D4563u;
constexpr std::uint32_t kLightIndicatorRight = 0xF9C8D7FCu;

// Verified GTA VI 1.0.2.1 vehicle dimension & watercraft classification natives.
constexpr std::uint64_t kGetEntityModelNative = 0x6DEF2C9A2589560Cull;
constexpr std::uint64_t kGetModelDimensionsNative = 0x2FAB58182347222Aull;
constexpr std::uint64_t kGetEntityLocalBBoxNative = 0x5BEB396E809C3855ull;
constexpr std::uint64_t kIsThisModelABoatNative = 0xA48BC4EA86630383ull;
constexpr std::uint64_t kIsThisModelAJetskiNative = 0xB9874E62FB539C94ull;
constexpr int kMaxBoatKindLookupsPerScan = 12;

constexpr float kDefaultHalfLenM = 2.4f;
constexpr float kDefaultHalfWidM = 1.0f;
constexpr int kMaxDimLookupsPerScan = 4;

constexpr double kEmitIntervalSec = 0.10;    // 10 Hz radar & GPS
constexpr double kMouseIntervalSec = 0.033;  // ~30 Hz mouse state while panel open
constexpr double kGcsIdleIntervalSec = 0.50; // ~2 Hz Glass Car Screen heartbeat when on foot
constexpr std::size_t kGcsMaxLinesPerTick = 16u;
constexpr std::size_t kGcsMaxCachedJsonBytes = 8192u;
constexpr float kMaxRadiusM = 205.0f;
constexpr float kMaxDzNearM = 3.8f;
constexpr float kMaxDzFarM = 5.0f;
constexpr float kMaxDzFarDistM = 60.0f;
constexpr float kFar = 999.0f;

constexpr float kMyLaneHalfW = 1.45f;
constexpr float kBehindHalfW = 1.85f;
constexpr float kSideInnerW = 1.35f;
constexpr float kSideOuterW = 5.0f;
constexpr float kOncomingOuterW = 4.45f; // Tighter than kSideOuterW so divided-highway median cars don't fake oncoming.

constexpr std::size_t kMaxVisCars = 16u;
constexpr float kVisMinFwdM = -4.0f;
constexpr float kVisMaxFwdM = 65.0f;
constexpr float kVisMaxAbsLatM = 10.5f;
constexpr std::size_t kBoatMaxVis = 32u;
constexpr float kBoatMaxRadiusM = 235.0f;
constexpr float kBoatVisMinFwdM = -25.0f;
constexpr float kBoatVisMaxFwdM = 220.0f;
constexpr float kBoatVisMaxAbsLatM = 55.0f;
constexpr float kBoatMaxDzM = 8.0f;

constexpr std::size_t kMinHostSize = offsetof(vise_host_api_v1, subscribe_event) + sizeof(void*);

using ScriptHandleFn = void (*)(void* entity, std::uint64_t out[2], int kind);

inline vise_str_view_t sv(const char* s) noexcept {
    return vise_str_view_t{s, s ? std::strlen(s) : 0u};
}

inline void log_msg(const vise_host_api_v1* host, vise_log_level_t lvl, const char* msg) noexcept {
    if (host && host->log) {
        host->log(host->ctx, lvl, sv(msg));
    }
}

inline float clean_f(float v) noexcept {
    if (!std::isfinite(v)) return 0.0f;
    return std::fabs(v) < 0.05f ? 0.0f : v;
}

class JsonBuf {
public:
    JsonBuf(char* buf, std::size_t cap) noexcept : buf_(buf), cap_(cap) {
        if (cap_ > 0) buf_[0] = '\0';
    }

    bool append_lit(const char* s) noexcept {
        const std::size_t n = std::strlen(s);
        if (len_ + n >= cap_) return false;
        std::memcpy(buf_ + len_, s, n);
        len_ += n;
        buf_[len_] = '\0';
        return true;
    }

    bool appendf(const char* fmt, ...) noexcept {
        if (len_ + 1u >= cap_) return false;
        va_list ap;
        va_start(ap, fmt);
        const int n = std::vsnprintf(buf_ + len_, cap_ - len_, fmt, ap);
        va_end(ap);
        if (n < 0 || static_cast<std::size_t>(n) >= cap_ - len_) {
            buf_[len_] = '\0';
            return false;
        }
        len_ += static_cast<std::size_t>(n);
        return true;
    }

    const char* data() const noexcept { return buf_; }
    std::size_t size() const noexcept { return len_; }
    std::size_t remaining() const noexcept { return cap_ > len_ ? (cap_ - len_ - 1u) : 0u; }

private:
    char* buf_ = nullptr;
    std::size_t cap_ = 0;
    std::size_t len_ = 0;
};

inline bool read_mem(std::uintptr_t addr, void* out, std::size_t len) noexcept {
    if (addr < 0x10000u || len == 0) return false;
    SIZE_T got = 0;
    return ::ReadProcessMemory(::GetCurrentProcess(), reinterpret_cast<LPCVOID>(addr), out, len, &got) != FALSE &&
           got == len;
}

template <typename T>
inline bool read_val(std::uintptr_t addr, T& out) noexcept {
    return read_mem(addr, &out, sizeof(T));
}

inline bool finite3(const float v[3], float limit) noexcept {
    return radar_math::finite3(v, limit);
}

inline bool unpack_position(std::uintptr_t entity, float out[3]) noexcept {
    std::uint8_t raw[16] = {};
    if (!read_mem(entity + kEntityPositionOff, raw, sizeof(raw))) return false;
    return radar_math::unpack_sector_pos(raw, out);
}

inline bool read_basis_2d(std::uintptr_t entity, float right2[2], float fwd2[2], float& out_fwd_slope) noexcept {
    float r[3] = {}, f[3] = {};
    if (!read_mem(entity + kEntityRightOff, r, sizeof(r)) || !read_mem(entity + kEntityForwardOff, f, sizeof(f)))
        return false;
    if (!finite3(r, 2.0f) || !finite3(f, 2.0f)) return false;
    const float rl = std::sqrt(r[0] * r[0] + r[1] * r[1]);
    const float fl = std::sqrt(f[0] * f[0] + f[1] * f[1]);
    if (rl < 0.05f || fl < 0.05f) return false;
    right2[0] = r[0] / rl;
    right2[1] = r[1] / rl;
    fwd2[0] = f[0] / fl;
    fwd2[1] = f[1] / fl;
    out_fwd_slope = std::clamp(f[2] / fl, -0.55f, 0.55f);
    return true;
}

inline bool slot_used(std::uint32_t flag, std::uint32_t mask) noexcept {
    return mask != 0u ? (flag & mask) == mask : flag != 0u;
}

inline std::uint64_t hash_mix_u32(std::uint64_t h, std::uint32_t v) noexcept {
    return (h ^ v) * 1099511628211ull;
}

inline std::uint64_t hash_mix_f32(std::uint64_t h, float v) noexcept {
    std::uint32_t u = 0;
    std::memcpy(&u, &v, sizeof(u));
    return hash_mix_u32(h, u);
}

struct PoolInfo {
    std::uintptr_t storage = 0;
    std::uintptr_t flags = 0;
    std::uint32_t size = 0;
    std::uint32_t count = 0;
    std::uint32_t mask = 0;
};

bool read_pool(std::uintptr_t base, std::uint32_t rva, PoolInfo& out, bool strict_vehicle = false) noexcept {
    std::uintptr_t at = 0;
    if (!read_val(base + rva, at) || at < 0x10000u) return false;
    std::uint8_t head[0x38] = {};
    if (!read_mem(at, head, sizeof(head))) return false;
    radar_math::RawPoolHeader h{};
    std::memcpy(&h.storage, head + 0x00, 8);
    std::memcpy(&h.stride, head + 0x08, 4);
    std::memcpy(&h.places, head + 0x0C, 4);
    std::memcpy(&h.used, head + 0x10, 4);
    std::memcpy(&h.flags, head + 0x28, 8);
    std::memcpy(&h.mask, head + 0x30, 4);
    if (!radar_math::validate_pool_header(h, strict_vehicle)) return false;
    out.storage = h.storage;
    out.size = h.stride;
    out.count = h.places;
    out.flags = h.flags;
    out.mask = h.mask;
    return true;
}

struct TrackedVeh {
    std::uint32_t id = 0;
    std::uintptr_t ent = 0;
    radar_math::VelocityTracker vel{};
    std::uint64_t stamp = 0;
};

struct VehDims {
    std::uintptr_t ent = 0;
    float half_len = kDefaultHalfLenM;
    float half_wid = kDefaultHalfWidM;
    bool real = false;
    std::uint64_t stamp = 0;
};

struct VisCar {
    float fwd = 0.0f;
    float lat = 0.0f;
    float hw = 1.0f;
    float hl = kDefaultHalfLenM;
    int dir = 0;
    int is_lead = 0;
    int blk = 0;
    std::uintptr_t ent = 0;
};

struct VehFootprint {
    float fwd = 0.0f;
    float lat = 0.0f;
    float hl = 2.6f;
    float hw = 1.2f;
};

struct VisPed {
    float fwd = 0.0f;
    float lat = 0.0f;
};

using radar_math::Vec3;

struct Vec2 {
    float fwd = 0.0f;
    float lat = 0.0f;
};

struct GpsInstrEntry {
    std::uint32_t idx = 0;
    std::uint32_t type = 0;
    std::uint32_t code = 0;
    std::uint32_t side = 0;
};

struct GpsCache {
    bool valid = false;
    bool instr_ok = false;
    int slot = -1;
    bool reversed = false;
    std::uint32_t raw_count = 0;
    std::uint64_t geom_sig = 0;
    std::uint64_t instr_sig = 0;
    std::uintptr_t slots_ptr = 0;
    std::uint64_t slots_stamp = 0;
    int tear_hold = 0;
    bool logged_bad_mgr = false;
    bool sent_exit_clear = false;
    float total_len = 0.0f;
    std::vector<float> raw_buf;
    std::vector<Vec3> pts;
    std::vector<float> cum_s;
    std::vector<float> ord_s_for_raw;
    std::vector<GpsInstrEntry> instrs;
    std::vector<Vec3> local_cands;
};

struct EntWaterKind {
    std::uintptr_t ent = 0;
    int is_water = -1; // -1 unknown, 0 land/air/other, 1 boat/jetski
    std::uint64_t stamp = 0;
};

struct State {
    const vise_host_api_v1* host = nullptr;
    vise_handle_t tick_handle{};
    vise_handle_t cmd_ev_handle{};
    vise_handle_t hud_ev_handle{};
    std::uintptr_t base = 0;
    ScriptHandleFn script_handle_fn = nullptr;
    bool has_natives = false;
    bool ready = false;
    bool logged_bad_build = false;
    bool logged_in_veh = false;
    bool dims_ok = false;
    int dims_fails = 0;
    double emit_acc = 0.0;
    double mouse_acc = 0.0;
    double road_acc = 1.0;
    double gcs_idle_acc = 0.0;
    double scan_clock = 0.0;
    std::uint64_t frame_stamp = 0;
    bool panel_open = false;
    bool is_boat = false;
    bool prev_lmb = false;
    std::unique_ptr<CarScreen> car_screen;
    bool gcs_started = false;
    bool gcs_logged_error = false;
    std::string gcs_last_hud;
    std::string gcs_last_radar;
    std::string gcs_last_gps;
    std::unordered_map<std::uint32_t, TrackedVeh> prev;
    std::unordered_map<std::uint32_t, VehDims> ent_dims;
    std::unordered_map<std::uint64_t, VehDims> model_dims;
    std::unordered_map<std::uint32_t, EntWaterKind> ent_is_water;
    std::unordered_map<std::uint64_t, int> model_is_water;
    bool logged_boat_kind_fail = false;
    double boat_filter_log_at = 0.0;
    std::vector<std::uint32_t> flags_buf;
    std::vector<std::uint8_t> veh_pool_buf;
    std::vector<std::uint32_t> ped_flags_buf;
    bool logged_bad_veh_pool = false;
    bool logged_ped_pool = false;
    bool logged_ped_fail = false;
    int road_my_lanes = 2;
    int road_lanes_cand = 2;
    int road_lanes_streak = 0;
    float road_ego_lat = 0.0f;
    bool road_ego_lat_ok = false;
    bool road_probe_logged = false;
    float road_last_x = 0.0f;
    float road_last_y = 0.0f;
    bool road_has_last = false;
    GpsCache gps{};
    GpsCache gps_stage{};
};

State g_state{};
std::atomic<bool> g_gcs_need_sync{false};

void ensure_gcs_started() noexcept {
    if (g_state.gcs_started) return;
    g_state.gcs_started = true;
    try {
        auto cs = std::make_unique<CarScreen>("coil-fsd", "Coil FSD", "target", "#4c9dff");
        cs->start([]() noexcept {
            // Runs on CarScreen worker thread: only flip an atomic flag (no host/game calls).
            g_gcs_need_sync.store(true, std::memory_order_release);
        });
        g_state.car_screen = std::move(cs);
        log_msg(g_state.host, VISE_LOG_INFO, "fsd-radar: Glass Car Screen bridge armed (id=coil-fsd, 127.0.0.1:47818)");
    } catch (...) {
        g_state.car_screen.reset();
        log_msg(g_state.host, VISE_LOG_WARN, "fsd-radar: failed to arm Glass Car Screen bridge");
    }
}

void push_gcs_state(bool in_veh) noexcept {
    if (!g_state.car_screen || !g_state.car_screen->connected()) return;
    const bool have_hud = radar_math::is_single_line_json_obj(g_state.gcs_last_hud, kGcsMaxCachedJsonBytes);
    const bool have_radar = in_veh && radar_math::is_single_line_json_obj(g_state.gcs_last_radar, kGcsMaxCachedJsonBytes);
    const bool have_gps = in_veh && radar_math::is_single_line_json_obj(g_state.gcs_last_gps, kGcsMaxCachedJsonBytes);

    std::string out;
    out.reserve(512u + (have_hud ? g_state.gcs_last_hud.size() : 0u) +
                (have_radar ? g_state.gcs_last_radar.size() : 0u) +
                (have_gps ? g_state.gcs_last_gps.size() : 0u));
    char hdr[192] = {};
    const int n = std::snprintf(
        hdr, sizeof(hdr),
        "{\"op\":\"tell\",\"data\":{\"type\":\"state\",\"v\":1,\"in_veh\":%s,\"lanes\":%d,\"ego_lat\":%.2f,\"lat_ok\":%s,\"hud\":",
        in_veh ? "true" : "false",
        g_state.road_my_lanes,
        static_cast<double>(clean_f(g_state.road_ego_lat)),
        g_state.road_ego_lat_ok ? "true" : "false");
    if (n <= 0 || static_cast<std::size_t>(n) >= sizeof(hdr)) return;
    out.append(hdr, static_cast<std::size_t>(n));
    out.append(have_hud ? g_state.gcs_last_hud : "null");
    out.append(",\"radar\":");
    out.append(have_radar ? g_state.gcs_last_radar : "null");
    out.append(",\"gps\":");
    out.append(have_gps ? g_state.gcs_last_gps : "null");
    out.append("}}");
    g_state.car_screen->send(out);
}

void poll_gcs_bridge(double dt_seconds) noexcept {
    if (!g_state.car_screen) return;
    if (g_state.car_screen->connected()) {
        std::string line;
        for (std::size_t count = 0u; count < kGcsMaxLinesPerTick && g_state.car_screen->next(line); ++count) {
            std::string op;
            if (radar_math::json_parse_string(line, "op", op) && op == "error") {
                if (!g_state.gcs_logged_error) {
                    g_state.gcs_logged_error = true;
                    std::string err_text;
                    radar_math::json_parse_string(line, "text", err_text);
                    std::string msg = "fsd-radar: Glass Car Screen error: " + err_text;
                    log_msg(g_state.host, VISE_LOG_WARN, msg.c_str());
                }
                continue;
            }
            std::string fsd_cmd;
            bool want_sync = false;
            if (radar_math::translate_gcs_cmd(line, fsd_cmd, want_sync)) {
                if (g_state.host && g_state.host->emit_event) {
                    g_state.host->emit_event(g_state.host->ctx, sv("fsd:cmd"),
                                             vise_str_view_t{fsd_cmd.data(), fsd_cmd.size()}, VISE_EVENT_EMIT_NONE);
                }
                if (want_sync) {
                    g_gcs_need_sync.store(true, std::memory_order_release);
                }
            }
        }
        if (g_gcs_need_sync.exchange(false, std::memory_order_acq_rel)) {
            if (g_state.host && g_state.host->emit_event) {
                static constexpr char kSyncCmd[] = "{\"cmd\":\"sync\"}";
                g_state.host->emit_event(g_state.host->ctx, sv("fsd:cmd"),
                                         vise_str_view_t{kSyncCmd, sizeof(kSyncCmd) - 1u}, VISE_EVENT_EMIT_NONE);
            }
            g_state.gcs_idle_acc = 0.0;
            push_gcs_state(g_state.logged_in_veh);
            return;
        }
        if (!g_state.logged_in_veh) {
            g_state.gcs_idle_acc += dt_seconds;
            if (g_state.gcs_idle_acc >= kGcsIdleIntervalSec) {
                g_state.gcs_idle_acc = 0.0;
                push_gcs_state(false);
            }
        }
    } else {
        g_state.gcs_idle_acc = 0.0;
    }
}

void emit_gps_inactive(bool pending = false) noexcept {
    if (!g_state.host || !g_state.host->emit_event) return;
    char buf[224] = {};
    const int n = std::snprintf(
        buf, sizeof(buf),
        "{\"ok\":true,\"active\":false,\"slot\":-1,\"pending\":%s,\"instr_ok\":false,"
        "\"rem_m\":0.0,\"dx\":0.0,\"dy\":0.0,\"dz\":0.0,\"off_m\":0.0,"
        "\"turn\":null,\"sharp\":null,\"ahead\":null,\"pts\":[]}",
        pending ? "true" : "false");
    if (n > 0 && static_cast<std::size_t>(n) < sizeof(buf)) {
        g_state.gcs_last_gps.assign(buf, static_cast<std::size_t>(n));
        g_state.host->emit_event(g_state.host->ctx, sv("fsd:gps"),
                                 vise_str_view_t{buf, static_cast<std::size_t>(n)}, VISE_EVENT_EMIT_NONE);
    }
}

bool query_gps_slot_pending(int slot_idx) noexcept {
    if (!g_state.host || !g_state.has_natives) return false;
    vise_native_ctx_v1 ctx{};
    ctx.size = sizeof(ctx);
    ctx.arg_count = 1u;
    ctx.args[0] = static_cast<std::uint64_t>(static_cast<std::uint32_t>(slot_idx));
    if (g_state.host->invoke_native(g_state.host->ctx, kIsPendingRouteInGpsSlotNative, &ctx) != VISE_OK) {
        return false;
    }
    return ctx.return_count >= 1u && (ctx.returns[0] & 0xFFu) != 0u;
}

bool resolve_game_image(const vise_host_api_v1* host, std::uintptr_t& out_base) noexcept {
    if (!host || !host->target_image) return false;
    vise_target_image_info_v1 img{};
    img.size = sizeof(img);
    if (host->target_image(host->ctx, &img) != VISE_OK || img.base_address < 0x10000u) return false;

    if (!radar_math::supported_image(img.build.data, img.build.len, img.coff_timestamp, img.image_size)) {
        if (!g_state.logged_bad_build) {
            g_state.logged_bad_build = true;
            char msg[192] = {};
            std::snprintf(msg, sizeof(msg),
                          "fsd-radar: unsupported game build (expected 1.0.2.1, received ts=0x%08X, sz=0x%llX); idle",
                          img.coff_timestamp, static_cast<unsigned long long>(img.image_size));
            log_msg(host, VISE_LOG_WARN, msg);
        }
        return false;
    }

    out_base = static_cast<std::uintptr_t>(img.base_address);
    std::uint8_t got[sizeof(kScriptHandlePrologue)] = {};
    if (read_mem(out_base + kScriptHandleRva, got, sizeof(got)) &&
        std::memcmp(got, kScriptHandlePrologue, sizeof(got)) == 0) {
        g_state.script_handle_fn = reinterpret_cast<ScriptHandleFn>(out_base + kScriptHandleRva);
    } else {
        g_state.script_handle_fn = nullptr;
    }
    int32_t nat_cap = 0;
    g_state.has_natives = host->invoke_native != nullptr && host->query_capability != nullptr &&
                          host->query_capability(host->ctx, sv("natives"), &nat_cap) == VISE_OK && nat_cap != 0;
    return true;
}

int read_npc_blinker(std::uintptr_t ent) noexcept {
    if (!g_state.host || !g_state.has_natives || !g_state.script_handle_fn || ent < 0x10000u) return 0;
    std::uint64_t handle[2] = {0u, 0u};
    g_state.script_handle_fn(reinterpret_cast<void*>(ent), handle, 2);
    if (handle[0] == 0u && handle[1] == 0u) return 0;
    auto query_channel = [&](std::uint32_t light_hash) noexcept -> bool {
        vise_native_ctx_v1 ctx{};
        ctx.size = sizeof(ctx);
        ctx.arg_count = 3u;
        ctx.args[0] = handle[0];
        ctx.args[1] = handle[1];
        ctx.args[2] = static_cast<std::uint64_t>(light_hash);
        if (g_state.host->invoke_native(g_state.host->ctx, kGetLightsStateNative, &ctx) != VISE_OK) return false;
        return ctx.return_count >= 1u && (ctx.returns[0] & 0xFFu) != 0u;
    };
    const bool left_on = query_channel(kLightIndicatorLeft);
    const bool right_on = query_channel(kLightIndicatorRight);
    if (left_on && !right_on) return 1;
    if (right_on && !left_on) return -1;
    return 0;
}

bool valid_dims(const float mn[3], const float mx[3], float& out_hl, float& out_hw) noexcept {
    const float w = mx[0] - mn[0];
    const float l = mx[1] - mn[1];
    const float h = mx[2] - mn[2];
    if (!std::isfinite(w) || !std::isfinite(l) || !std::isfinite(h)) return false;
    if (w < 0.3f || w > 12.0f || l < 0.5f || l > 35.0f || h < 0.3f || h > 20.0f) return false;
    out_hw = std::clamp(std::max(std::fabs(mn[0]), std::fabs(mx[0])), 0.35f, 4.5f);
    out_hl = std::clamp(std::max(std::fabs(mn[1]), std::fabs(mx[1])), 0.6f, 16.0f);
    return true;
}

VehDims get_vehicle_dims(std::uint32_t eid, std::uintptr_t ent, int& lookups_left) noexcept {
    auto it = g_state.ent_dims.find(eid);
    if (it != g_state.ent_dims.end() && it->second.ent == ent) {
        it->second.stamp = g_state.frame_stamp;
        return it->second;
    }
    VehDims fallback{ent, kDefaultHalfLenM, kDefaultHalfWidM, false, g_state.frame_stamp};
    if (!g_state.host || !g_state.has_natives || !g_state.script_handle_fn || ent < 0x10000u ||
        lookups_left <= 0 || g_state.dims_fails >= 12) {
        return fallback;
    }
    --lookups_left;
    std::uint64_t handle[2] = {0u, 0u};
    g_state.script_handle_fn(reinterpret_cast<void*>(ent), handle, 2);
    if (handle[0] == 0u && handle[1] == 0u) return fallback;

    std::uint64_t model_hash = 0u;
    {
        vise_native_ctx_v1 mctx{};
        mctx.size = sizeof(mctx);
        mctx.arg_count = 2u;
        mctx.args[0] = handle[0];
        mctx.args[1] = handle[1];
        if (g_state.host->invoke_native(g_state.host->ctx, kGetEntityModelNative, &mctx) == VISE_OK &&
            mctx.return_count >= 1u) {
            model_hash = mctx.returns[0];
        }
    }
    if (model_hash != 0u) {
        auto mit = g_state.model_dims.find(model_hash);
        if (mit != g_state.model_dims.end()) {
            VehDims d = mit->second;
            d.ent = ent;
            d.stamp = g_state.frame_stamp;
            g_state.ent_dims[eid] = d;
            return d;
        }
    }

    float hl = 0.0f, hw = 0.0f;
    bool got = false;
    if (model_hash != 0u) {
        alignas(16) float mn[8] = {}, mx[8] = {};
        vise_native_ctx_v1 dctx{};
        dctx.size = sizeof(dctx);
        dctx.arg_count = 3u;
        dctx.args[0] = model_hash;
        dctx.args[1] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mn));
        dctx.args[2] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mx));
        if (g_state.host->invoke_native(g_state.host->ctx, kGetModelDimensionsNative, &dctx) == VISE_OK &&
            valid_dims(mn, mx, hl, hw)) {
            got = true;
        }
    }
    if (!got) {
        alignas(16) float mn[8] = {}, mx[8] = {};
        vise_native_ctx_v1 bctx{};
        bctx.size = sizeof(bctx);
        bctx.arg_count = 4u;
        bctx.args[0] = handle[0];
        bctx.args[1] = handle[1];
        bctx.args[2] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mn));
        bctx.args[3] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(mx));
        if (g_state.host->invoke_native(g_state.host->ctx, kGetEntityLocalBBoxNative, &bctx) == VISE_OK &&
            valid_dims(mn, mx, hl, hw)) {
            got = true;
        }
    }
    if (got) {
        g_state.dims_ok = true;
        g_state.dims_fails = 0;
        VehDims d{ent, hl, hw, true, g_state.frame_stamp};
        g_state.ent_dims[eid] = d;
        if (model_hash != 0u) g_state.model_dims[model_hash] = d;
        return d;
    }
    ++g_state.dims_fails;
    g_state.ent_dims[eid] = fallback;
    return fallback;
}

// Returns 1 if entity is a boat/jetski, 0 if land/air/other, -1 if not yet resolved or native unavailable.
int get_is_watercraft(std::uint32_t eid, std::uintptr_t ent, int& lookups_left) noexcept {
    auto it = g_state.ent_is_water.find(eid);
    if (it != g_state.ent_is_water.end() && it->second.ent == ent) {
        it->second.stamp = g_state.frame_stamp;
        return it->second.is_water;
    }
    if (!g_state.host || !g_state.has_natives || !g_state.script_handle_fn || ent < 0x10000u || lookups_left <= 0) {
        return -1;
    }
    --lookups_left;
    std::uint64_t handle[2] = {0u, 0u};
    g_state.script_handle_fn(reinterpret_cast<void*>(ent), handle, 2);
    if (handle[0] == 0u && handle[1] == 0u) return -1;

    vise_native_ctx_v1 mctx{};
    mctx.size = sizeof(mctx);
    mctx.arg_count = 2u;
    mctx.args[0] = handle[0];
    mctx.args[1] = handle[1];
    const vise_status_t mst = g_state.host->invoke_native(g_state.host->ctx, kGetEntityModelNative, &mctx);
    if (mst != VISE_OK || mctx.return_count < 1u || mctx.returns[0] == 0u) {
        if (!g_state.logged_boat_kind_fail) {
            g_state.logged_boat_kind_fail = true;
            char msg[160];
            std::snprintf(msg, sizeof(msg), "fsd-radar: boat filter GET_ENTITY_MODEL failed st=%d ret=%u",
                          static_cast<int>(mst), static_cast<unsigned>(mctx.return_count));
            log_msg(g_state.host, VISE_LOG_WARN, msg);
        }
        return -1;
    }
    const std::uint64_t model_hash = mctx.returns[0];
    auto mit = g_state.model_is_water.find(model_hash);
    if (mit != g_state.model_is_water.end()) {
        g_state.ent_is_water[eid] = EntWaterKind{ent, mit->second, g_state.frame_stamp};
        return mit->second;
    }

    auto query_model_bool = [&](std::uint64_t native_hash, const char* label, bool& out_val) noexcept -> bool {
        vise_native_ctx_v1 ctx{};
        ctx.size = sizeof(ctx);
        ctx.arg_count = 1u;
        ctx.args[0] = model_hash;
        const vise_status_t st = g_state.host->invoke_native(g_state.host->ctx, native_hash, &ctx);
        if (st != VISE_OK || ctx.return_count < 1u) {
            if (!g_state.logged_boat_kind_fail) {
                g_state.logged_boat_kind_fail = true;
                char msg[180];
                std::snprintf(msg, sizeof(msg), "fsd-radar: boat filter %s failed st=%d ret=%u",
                              label, static_cast<int>(st), static_cast<unsigned>(ctx.return_count));
                log_msg(g_state.host, VISE_LOG_WARN, msg);
            }
            return false;
        }
        out_val = (ctx.returns[0] & 0xFFu) != 0u;
        return true;
    };

    bool is_boat = false;
    bool is_jetski = false;
    if (!query_model_bool(kIsThisModelABoatNative, "IS_THIS_MODEL_A_BOAT", is_boat)) return -1;
    if (!is_boat && !query_model_bool(kIsThisModelAJetskiNative, "IS_THIS_MODEL_A_JETSKI", is_jetski)) return -1;

    const int kind = (is_boat || is_jetski) ? 1 : 0;
    g_state.model_is_water[model_hash] = kind;
    g_state.ent_is_water[eid] = EntWaterKind{ent, kind, g_state.frame_stamp};
    return kind;
}

float update_speed(std::uint32_t id, std::uintptr_t ent, const float pos[3], double now) noexcept {
    auto it = g_state.prev.find(id);
    if (it == g_state.prev.end() || it->second.id != id || it->second.ent != ent) {
        TrackedVeh tv{};
        tv.id = id;
        tv.ent = ent;
        tv.vel.reset(now, pos[0], pos[1]);
        tv.stamp = g_state.frame_stamp;
        g_state.prev[id] = tv;
        return -1.0f;
    }
    float spd = -1.0f;
    it->second.vel.update(now, pos[0], pos[1], spd);
    it->second.stamp = g_state.frame_stamp;
    return spd;
}

inline float dist2d(const Vec3& a, const Vec3& b) noexcept {
    return std::hypot(a.x - b.x, a.y - b.y);
}

inline float dist2d_raw(const float a[3], const float b[3]) noexcept {
    return std::hypot(a[0] - b[0], a[1] - b[1]);
}

inline float dist3d(const Vec3& a, const Vec3& b) noexcept {
    const float dx = a.x - b.x;
    const float dy = a.y - b.y;
    const float dz = a.z - b.z;
    return std::sqrt(dx * dx + dy * dy + dz * dz);
}

std::uintptr_t resolve_gps_slots() noexcept {
    if (g_state.gps.slots_ptr >= 0x10000u && (g_state.frame_stamp - g_state.gps.slots_stamp) < 10u) {
        return g_state.gps.slots_ptr;
    }
    g_state.gps.slots_stamp = g_state.frame_stamp;
    std::uintptr_t mgr = 0;
    if (!read_val(g_state.base + kGpsMgrPtrRva, mgr) || mgr < 0x10000u) {
        g_state.gps.slots_ptr = 0;
        return 0;
    }
    if (mgr != g_state.base + kGpsManagerRva) {
        if (!g_state.gps.logged_bad_mgr) {
            g_state.gps.logged_bad_mgr = true;
            char msg[160] = {};
            std::snprintf(msg, sizeof(msg),
                          "fsd-radar: unexpected GPS manager ptr 0x%llX (expected 0x%llX); GPS disabled",
                          static_cast<unsigned long long>(mgr),
                          static_cast<unsigned long long>(g_state.base + kGpsManagerRva));
            log_msg(g_state.host, VISE_LOG_WARN, msg);
        }
        g_state.gps.slots_ptr = 0;
        return 0;
    }
    std::uintptr_t slots = 0;
    if (!read_val(mgr + kGpsSlotsOff, slots) || slots < 0x10000u) {
        g_state.gps.slots_ptr = 0;
        return 0;
    }
    g_state.gps.slots_ptr = slots;
    return slots;
}

bool project_car_on_route(const std::vector<Vec3>& pts, const std::vector<float>& cum_s,
                          const Vec3& car, const float* my_fwd, float& out_s, float& out_off_m) noexcept {
    return radar_math::project_on_route(pts, cum_s, car, my_fwd, out_s, out_off_m);
}

Vec3 interp_route(const std::vector<Vec3>& pts, const std::vector<float>& cum_s, float s) noexcept {
    if (pts.empty()) return Vec3{};
    if (s <= 0.0f || pts.size() == 1u) return pts.front();
    if (s >= cum_s.back()) return pts.back();
    auto it = std::upper_bound(cum_s.begin() + 1, cum_s.end() - 1, s);
    const std::size_t idx = static_cast<std::size_t>(it - cum_s.begin()) - 1u;
    const float seg = cum_s[idx + 1u] - cum_s[idx];
    const float t = seg > 0.001f ? std::clamp((s - cum_s[idx]) / seg, 0.0f, 1.0f) : 0.0f;
    const Vec3& a = pts[idx];
    const Vec3& b = pts[idx + 1u];
    return Vec3{a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t};
}

void build_ordered_route(GpsCache& gps, std::uint32_t count, const Vec3& car, const float my_fwd[2]) noexcept {
    const float* raw = gps.raw_buf.data();
    const float first[3] = {raw[0], raw[1], raw[2]};
    const float last[3] = {raw[static_cast<std::size_t>(count - 1u) * 4u],
                           raw[static_cast<std::size_t>(count - 1u) * 4u + 1u],
                           raw[static_cast<std::size_t>(count - 1u) * 4u + 2u]};
    const float d_front = dist2d_raw(first, &car.x);
    const float d_back = dist2d_raw(last, &car.x);

    bool backwards = false;
    if (std::fabs(d_front - d_back) > 15.0f) {
        backwards = (d_back < d_front);
    } else if (count >= 2u) {
        // Loop / equidistant ends: pick the end whose outgoing tangent aligns better with car heading.
        const float fx = raw[4] - raw[0];
        const float fy = raw[5] - raw[1];
        const float fl = std::hypot(fx, fy);
        const std::size_t bi = static_cast<std::size_t>(count - 1u) * 4u;
        const std::size_t pi = static_cast<std::size_t>(count - 2u) * 4u;
        const float bx = raw[pi] - raw[bi];
        const float by = raw[pi + 1u] - raw[bi + 1u];
        const float bl = std::hypot(bx, by);
        const float df = fl > 0.05f ? (fx * my_fwd[0] + fy * my_fwd[1]) / fl : -1.0f;
        const float db = bl > 0.05f ? (bx * my_fwd[0] + by * my_fwd[1]) / bl : -1.0f;
        backwards = (db > df);
    }

    gps.reversed = backwards;
    gps.raw_count = count;
    gps.pts.clear();
    gps.cum_s.clear();
    gps.pts.reserve(count);
    gps.cum_s.reserve(count);
    gps.ord_s_for_raw.assign(count, 0.0f);

    float acc_s = 0.0f;
    for (std::uint32_t k = 0; k < count; ++k) {
        const std::uint32_t ridx = backwards ? (count - 1u - k) : k;
        const std::size_t off = static_cast<std::size_t>(ridx) * 4u;
        const Vec3 q{raw[off], raw[off + 1u], raw[off + 2u]};
        if (!gps.pts.empty()) {
            const float step_2d = dist2d(gps.pts.back(), q);
            if (step_2d < 0.05f) {
                gps.ord_s_for_raw[ridx] = acc_s;
                continue;
            }
            acc_s += dist3d(gps.pts.back(), q);
        }
        gps.pts.push_back(q);
        gps.cum_s.push_back(acc_s);
        gps.ord_s_for_raw[ridx] = acc_s;
    }
    gps.total_len = gps.cum_s.empty() ? 0.0f : gps.cum_s.back();
}

void read_gps_instructions(std::uintptr_t slot_addr, GpsCache& gps, std::uint32_t raw_count) noexcept {
    std::uint32_t cap = 0, live = 0;
    std::uintptr_t ptr = 0;
    if (!read_val(slot_addr + kGpsInstrCapOff, cap) || !read_val(slot_addr + kGpsInstrLiveOff, live) ||
        !read_val(slot_addr + kGpsInstrPtrOff, ptr) || cap > kGpsMaxInstr || live > cap ||
        (live > 0u && ptr < 0x10000u)) {
        gps.instrs.clear();
        gps.instr_sig = 0;
        gps.instr_ok = false;
        return;
    }
    std::uint64_t isig = 1469598103934665603ull;
    isig = hash_mix_u32(isig, cap);
    isig = hash_mix_u32(isig, live);
    isig = hash_mix_u32(isig, static_cast<std::uint32_t>(ptr & 0xFFFFFFFFu));
    isig = hash_mix_u32(isig, static_cast<std::uint32_t>(ptr >> 32));
    if (live == 0u) {
        gps.instrs.clear();
        gps.instr_sig = isig;
        gps.instr_ok = true;
        return;
    }
    std::uint32_t raw_i[kGpsMaxInstr * 4u] = {};
    if (!read_mem(ptr, raw_i, static_cast<std::size_t>(live) * 16u)) {
        gps.instrs.clear();
        gps.instr_sig = 0;
        gps.instr_ok = false;
        return;
    }
    for (std::uint32_t i = 0; i < live; ++i) {
        isig = hash_mix_u32(isig, raw_i[i * 4u]);
        isig = hash_mix_u32(isig, raw_i[i * 4u + 1u]);
        isig = hash_mix_u32(isig, raw_i[i * 4u + 2u]);
        isig = hash_mix_u32(isig, raw_i[i * 4u + 3u]);
    }
    gps.instr_ok = true;
    if (isig == gps.instr_sig && !gps.instrs.empty()) return;
    gps.instr_sig = isig;
    gps.instrs.clear();
    gps.instrs.reserve(live);
    for (std::uint32_t i = 0; i < live; ++i) {
        const std::uint32_t idx = raw_i[i * 4u];
        const std::uint32_t type = raw_i[i * 4u + 1u];
        const std::uint32_t code = raw_i[i * 4u + 2u];
        const std::uint32_t side = raw_i[i * 4u + 3u];
        if (idx >= raw_count) continue;
        gps.instrs.push_back(GpsInstrEntry{idx, type, code, side});
    }
}

inline bool heading_2d_at(const GpsCache& gps, float s, float out[2]) noexcept {
    const float a_s = std::max(0.0f, s - 1.5f);
    const float b_s = std::min(gps.total_len, s + 1.5f);
    if (b_s - a_s < 0.5f) return false;
    const Vec3 a = interp_route(gps.pts, gps.cum_s, a_s);
    const Vec3 b = interp_route(gps.pts, gps.cum_s, b_s);
    const float dx = b.x - a.x;
    const float dy = b.y - a.y;
    const float len = std::hypot(dx, dy);
    if (len < 0.25f) return false;
    out[0] = dx / len;
    out[1] = dy / len;
    return true;
}

inline float signed_turn_rad(const float h1[2], const float h2[2]) noexcept {
    const float cross = h1[0] * h2[1] - h1[1] * h2[0];
    const float dot = h1[0] * h2[0] + h1[1] * h2[1];
    return std::atan2(cross, dot);
}

// Local heading change across [s - window_m, s + window_m] (degrees, + left / - right).
// Steps through the stretch so hairpins/U-turns accumulate cleanly instead of flipping sign.
bool local_turn_angle_deg(const GpsCache& gps, float s, float window_m, float& out_deg) noexcept {
    if (gps.pts.size() < 2u || gps.total_len < 6.0f) return false;
    const float b0 = std::max(0.0f, s - window_m);
    const float a1 = std::min(gps.total_len, s + window_m);
    if (s - b0 < 3.0f || a1 - s < 3.0f) return false;
    float prev[2] = {};
    if (!heading_2d_at(gps, b0, prev)) return false;
    float total = 0.0f;
    for (float x = b0 + 3.0f; x < a1; x += 3.0f) {
        float h[2] = {};
        if (!heading_2d_at(gps, x, h)) continue;
        total += signed_turn_rad(prev, h);
        prev[0] = h[0];
        prev[1] = h[1];
    }
    float end_h[2] = {};
    if (heading_2d_at(gps, a1, end_h)) {
        total += signed_turn_rad(prev, end_h);
    }
    constexpr float kRadToDeg = 57.29577951308232f;
    out_deg = total * kRadToDeg;
    return std::isfinite(out_deg);
}

struct SharpBend {
    bool found = false;
    int dir = 0; // +1 left, -1 right
    float ang = 0.0f;
    float dist_m = 0.0f;
};

SharpBend find_first_sharp_bend(const GpsCache& gps, float car_s) noexcept {
    SharpBend best{};
    const float scan_from = std::max(0.0f, car_s + 2.0f);
    const float scan_to = std::min(gps.total_len, car_s + kGpsSharpScanM);
    bool in_bend = false;
    int cur_dir = 0;
    float start_s = 0.0f;
    float last_s = 0.0f;
    float peak_ang = 0.0f;

    for (float s = scan_from; s <= scan_to; s += 2.0f) {
        float deg = 0.0f;
        const bool ok = local_turn_angle_deg(gps, s, kGpsTurnWindowM, deg);
        const bool is_sharp = ok && std::fabs(deg) >= kGpsSharpMinDeg;
        const int d = deg >= 0.0f ? 1 : -1;
        if (in_bend && (!is_sharp || d != cur_dir)) {
            best.found = true;
            best.dir = cur_dir;
            best.ang = peak_ang;
            best.dist_m = std::max(0.0f, (start_s + last_s) * 0.5f - car_s);
            return best;
        }
        if (is_sharp) {
            if (!in_bend) {
                in_bend = true;
                cur_dir = d;
                start_s = s;
                peak_ang = std::fabs(deg);
            } else if (std::fabs(deg) > peak_ang) {
                peak_ang = std::fabs(deg);
            }
            last_s = s;
        }
    }
    if (in_bend) {
        best.found = true;
        best.dir = cur_dir;
        best.ang = peak_ang;
        best.dist_m = std::max(0.0f, (start_s + last_s) * 0.5f - car_s);
    }
    return best;
}

enum class SlotReadResult {
    Empty,
    Tear,
    Ready,
};

SlotReadResult try_load_gps_slot(std::uintptr_t slot_addr, int slot_idx, const Vec3& car,
                                 const float my_fwd[2], GpsCache& gps,
                                 float& out_car_s, float& out_off_m) noexcept {
    if (slot_idx == kGpsMissionSlot) {
        std::uint8_t kind = 0;
        if (!read_val(slot_addr + kGpsKindOff, kind) || kind == kGpsThroughPoints) {
            return SlotReadResult::Empty;
        }
    }

    std::uint32_t count = 0;
    if (!read_val(slot_addr + kGpsCountOff, count)) return SlotReadResult::Empty;
    if (count < 2u || count > kGpsMaxPoints) return SlotReadResult::Empty;

    float slot_len = 0.0f;
    read_val(slot_addr + kGpsLengthOff, slot_len);
    if (!std::isfinite(slot_len) || slot_len < 0.0f || slot_len > 200000.0f) {
        slot_len = 0.0f;
    }

    // Fast signature check (~64 bytes read) to skip copying the full point buffer when unchanged.
    float p_first[4] = {}, p_mid[4] = {}, p_last[4] = {};
    const std::uint32_t mid_idx = count / 2u;
    if (!read_mem(slot_addr + kGpsPointsOff, p_first, 16u) ||
        !read_mem(slot_addr + kGpsPointsOff + static_cast<std::size_t>(mid_idx) * 16u, p_mid, 16u) ||
        !read_mem(slot_addr + kGpsPointsOff + static_cast<std::size_t>(count - 1u) * 16u, p_last, 16u)) {
        return SlotReadResult::Tear;
    }
    if (!finite3(p_first, 80000.0f) || !finite3(p_mid, 80000.0f) || !finite3(p_last, 80000.0f)) {
        return SlotReadResult::Tear;
    }

    std::uint64_t sig = 1469598103934665603ull;
    sig = hash_mix_u32(sig, static_cast<std::uint32_t>(slot_idx));
    sig = hash_mix_u32(sig, count);
    sig = hash_mix_f32(sig, slot_len);
    sig = hash_mix_f32(sig, p_first[0]);
    sig = hash_mix_f32(sig, p_first[1]);
    sig = hash_mix_f32(sig, p_mid[0]);
    sig = hash_mix_f32(sig, p_mid[1]);
    sig = hash_mix_f32(sig, p_last[0]);
    sig = hash_mix_f32(sig, p_last[1]);

    const float max_off = (slot_idx == kGpsWaypointSlot) ? kGpsWaypointMaxOffM : kGpsMissionMaxOffM;
    const bool cache_hit = (gps.valid && gps.slot == slot_idx && gps.geom_sig == sig && gps.pts.size() >= 2u);
    if (!cache_hit) {
        GpsCache& stage = g_state.gps_stage;
        stage.raw_buf.resize(static_cast<std::size_t>(count) * 4u);
        if (!read_mem(slot_addr + kGpsPointsOff, stage.raw_buf.data(), stage.raw_buf.size() * sizeof(float))) {
            return SlotReadResult::Tear;
        }
        for (std::uint32_t i = 0; i < count; ++i) {
            const float* p = &stage.raw_buf[static_cast<std::size_t>(i) * 4u];
            if (!finite3(p, 80000.0f) || std::fabs(p[2]) > 10000.0f) {
                return SlotReadResult::Tear;
            }
        }
        build_ordered_route(stage, count, car, my_fwd);
        if (stage.pts.size() < 2u || stage.total_len < 2.0f) {
            return SlotReadResult::Empty;
        }
        float stage_s = 0.0f, stage_off_m = kFar;
        if (!project_car_on_route(stage.pts, stage.cum_s, car, my_fwd, stage_s, stage_off_m) || stage_off_m > max_off) {
            return SlotReadResult::Empty;
        }
        // Commit validated staging route into active cache (O(1) buffer swaps, never clobbers on reject).
        gps.raw_buf.swap(stage.raw_buf);
        gps.pts.swap(stage.pts);
        gps.cum_s.swap(stage.cum_s);
        gps.ord_s_for_raw.swap(stage.ord_s_for_raw);
        gps.reversed = stage.reversed;
        gps.raw_count = stage.raw_count;
        gps.total_len = stage.total_len;
        gps.valid = true;
        gps.instr_ok = false;
        gps.slot = slot_idx;
        gps.geom_sig = sig;
        gps.instr_sig = 0;
        gps.instrs.clear();

        read_gps_instructions(slot_addr, gps, gps.raw_count);
        out_car_s = stage_s;
        out_off_m = stage_off_m;
        return SlotReadResult::Ready;
    }

    float car_s = 0.0f, off_m = kFar;
    if (!project_car_on_route(gps.pts, gps.cum_s, car, my_fwd, car_s, off_m) || off_m > max_off) {
        return SlotReadResult::Empty;
    }

    read_gps_instructions(slot_addr, gps, gps.raw_count);
    out_car_s = car_s;
    out_off_m = off_m;
    return SlotReadResult::Ready;
}

void sample_local_route(const GpsCache& gps, float car_s, const Vec3& car,
                        const float my_right[2], const float my_fwd[2],
                        std::vector<Vec2>& out_pts) noexcept {
    out_pts.clear();
    if (gps.pts.size() < 2u || gps.total_len < 1.0f) return;

    const float start_s = std::clamp(car_s, 0.0f, gps.total_len);
    const float end_s = std::min(gps.total_len, start_s + kGpsLookaheadM);
    const float span = end_s - start_s;
    if (span < 1.0f) return;

    // Collect world-space candidates: start, interior raw vertices, and end.
    std::vector<Vec3>& cands = g_state.gps.local_cands;
    cands.clear();
    cands.reserve(64u);
    cands.push_back(interp_route(gps.pts, gps.cum_s, start_s));
    for (std::size_t i = 0; i < gps.pts.size(); ++i) {
        const float s = gps.cum_s[i];
        if (s <= start_s + 0.4f) continue;
        if (s >= end_s - 0.4f) break;
        if (dist2d(cands.back(), gps.pts[i]) >= 0.4f) {
            cands.push_back(gps.pts[i]);
        }
    }
    const Vec3 end_pt = interp_route(gps.pts, gps.cum_s, end_s);
    if (dist2d(cands.back(), end_pt) >= 0.25f || cands.size() == 1u) {
        cands.push_back(end_pt);
    }

    // If too many vertices, drop the least-deviating interior point (curvature-preserving).
    while (cands.size() > kGpsMaxOutPts) {
        std::size_t drop_idx = 1u;
        float best_err = std::numeric_limits<float>::infinity();
        for (std::size_t i = 1u; i + 1u < cands.size(); ++i) {
            const Vec3& a = cands[i - 1u];
            const Vec3& b = cands[i];
            const Vec3& c = cands[i + 1u];
            const float ex = c.x - a.x;
            const float ey = c.y - a.y;
            const float seg = std::hypot(ex, ey);
            float err = 0.0f;
            if (seg > 1e-4f) {
                err = std::fabs((b.x - a.x) * ey - (b.y - a.y) * ex) / seg;
            } else {
                err = dist2d(a, b);
            }
            if (err < best_err) {
                best_err = err;
                drop_idx = i;
            }
        }
        cands.erase(cands.begin() + static_cast<std::ptrdiff_t>(drop_idx));
    }

    // If sparse on a straight/gentle stretch, subdivide longest segments up to kGpsMaxOutPts.
    const float target_step = std::max(4.0f, span / static_cast<float>(kGpsMaxOutPts - 1u));
    while (cands.size() < kGpsMaxOutPts) {
        std::size_t split_idx = 0u;
        float max_seg = target_step * 1.35f;
        for (std::size_t i = 0; i + 1u < cands.size(); ++i) {
            const float d = dist2d(cands[i], cands[i + 1u]);
            if (d > max_seg) {
                max_seg = d;
                split_idx = i + 1u;
            }
        }
        if (split_idx == 0u) break;
        const Vec3& a = cands[split_idx - 1u];
        const Vec3& b = cands[split_idx];
        cands.insert(cands.begin() + static_cast<std::ptrdiff_t>(split_idx),
                     Vec3{(a.x + b.x) * 0.5f, (a.y + b.y) * 0.5f, (a.z + b.z) * 0.5f});
    }

    out_pts.reserve(cands.size());
    for (const Vec3& p : cands) {
        const float dx = p.x - car.x;
        const float dy = p.y - car.y;
        const float fwd = dx * my_fwd[0] + dy * my_fwd[1];
        const float lat = dx * my_right[0] + dy * my_right[1];
        out_pts.push_back(Vec2{fwd, lat});
    }
}

void update_and_emit_gps(const float my_pos[3], const float my_right[2], const float my_fwd[2]) noexcept {
    if (!g_state.host || !g_state.host->emit_event) return;
    g_state.gps.sent_exit_clear = false;

    const bool slot0_pending = query_gps_slot_pending(kGpsWaypointSlot);
    const std::uintptr_t slots = resolve_gps_slots();
    if (slots < 0x10000u) {
        g_state.gps.valid = false;
        g_state.gps.instr_ok = false;
        g_state.gps.slot = -1;
        g_state.gps.tear_hold = 0;
        emit_gps_inactive(slot0_pending);
        return;
    }

    const Vec3 car{my_pos[0], my_pos[1], my_pos[2]};
    float car_s = 0.0f;
    float off_m = kFar;
    bool found = false;
    bool saw_tear = false;

    // Slot 0 (player waypoint) preferred; Slot 1 (mission route) fallback (skipping race kind 3).
    const int slot_order[2] = {kGpsWaypointSlot, kGpsMissionSlot};
    for (int sidx : slot_order) {
        const std::uintptr_t saddr = slots + static_cast<std::uintptr_t>(sidx) * kGpsSlotSize;
        const SlotReadResult r = try_load_gps_slot(saddr, sidx, car, my_fwd, g_state.gps, car_s, off_m);
        if (r == SlotReadResult::Ready) {
            found = true;
            g_state.gps.tear_hold = 0;
            break;
        }
        if (r == SlotReadResult::Tear) {
            saw_tear = true;
            // Don't fall through to Slot 1 when cached valid Slot 0 hit a transient read tear.
            if (sidx == kGpsWaypointSlot && g_state.gps.valid && g_state.gps.slot == kGpsWaypointSlot) {
                break;
            }
        }
    }

    if (!found) {
        // Hold last valid route briefly across a single mid-write game tear to prevent UI flicker.
        const float hold_max_off = (g_state.gps.slot == kGpsWaypointSlot) ? kGpsWaypointMaxOffM : kGpsMissionMaxOffM;
        if (saw_tear && g_state.gps.valid && g_state.gps.tear_hold < kGpsMaxTearHoldTicks) {
            ++g_state.gps.tear_hold;
            if (!project_car_on_route(g_state.gps.pts, g_state.gps.cum_s, car, my_fwd, car_s, off_m) ||
                off_m > hold_max_off) {
                g_state.road_has_last = false;
                g_state.road_acc = 1.0;
                g_state.gps.valid = false;
                g_state.gps.instr_ok = false;
                g_state.gps.slot = -1;
                emit_gps_inactive(slot0_pending);
                return;
            }
        } else {
            g_state.road_has_last = false;
            g_state.road_acc = 1.0;
            g_state.gps.valid = false;
            g_state.gps.instr_ok = false;
            g_state.gps.slot = -1;
            g_state.gps.geom_sig = 0;
            g_state.gps.instr_sig = 0;
            g_state.gps.tear_hold = 0;
            emit_gps_inactive(slot0_pending);
            return;
        }
    }

    const GpsCache& gps = g_state.gps;
    const float rem_m = std::max(0.0f, gps.total_len - car_s);
    const Vec3& dest = gps.pts.back();

    // Nearest upcoming turn instruction (type == 2, code != 0) + local 15 m turn angle.
    bool has_turn = false;
    int turn_code = 0;
    int turn_side = 0;
    float turn_dist = std::numeric_limits<float>::infinity();
    float turn_s = 0.0f;
    for (const GpsInstrEntry& in : gps.instrs) {
        if (in.type != 2u || in.code == 0u || in.idx >= gps.ord_s_for_raw.size()) continue;
        const float inst_s = gps.ord_s_for_raw[in.idx];
        const float d = inst_s - car_s;
        if (d < -2.0f) continue;
        if (d < turn_dist) {
            turn_dist = d;
            turn_s = inst_s;
            turn_code = static_cast<int>(in.code);
            turn_side = static_cast<int>(in.side);
            has_turn = true;
        }
    }
    const float turn_dist_clamped = has_turn ? std::max(0.0f, turn_dist) : 0.0f;
    float turn_ang = 0.0f;
    if (has_turn) {
        float signed_deg = 0.0f;
        if (local_turn_angle_deg(gps, turn_s, kGpsTurnWindowM, signed_deg)) {
            turn_ang = std::fabs(signed_deg);
        }
    }

    // Nearest upcoming local sharp bend (>= 30 deg across +/- 15 m window, 0..150 m ahead).
    const SharpBend sharp = find_first_sharp_bend(gps, car_s);

    // Overtake / lane-hold lookahead point (~480 m ahead along route, clamped to route end).
    const float ahead_s = std::min(gps.total_len, std::max(0.0f, car_s) + kGpsAheadTargetM);
    const float ahead_dist_m = std::max(0.0f, ahead_s - car_s);
    const Vec3 ahead_pt = interp_route(gps.pts, gps.cum_s, ahead_s);

    std::vector<Vec2> local_pts;
    sample_local_route(gps, car_s, car, my_right, my_fwd, local_pts);

    char raw_json[2048] = {};
    JsonBuf jb(raw_json, sizeof(raw_json));
    if (!jb.appendf("{\"ok\":true,\"active\":true,\"slot\":%d,\"pending\":%s,\"instr_ok\":%s,\"rem_m\":%.1f,"
                    "\"dx\":%.1f,\"dy\":%.1f,\"dz\":%.1f,\"off_m\":%.1f,",
                    gps.slot, slot0_pending ? "true" : "false", gps.instr_ok ? "true" : "false",
                    static_cast<double>(clean_f(rem_m)),
                    static_cast<double>(clean_f(dest.x)), static_cast<double>(clean_f(dest.y)),
                    static_cast<double>(clean_f(dest.z)), static_cast<double>(clean_f(off_m)))) {
        return;
    }
    if (has_turn) {
        if (!jb.appendf("\"turn\":{\"code\":%d,\"side\":%d,\"dist_m\":%.1f,\"ang\":%.1f},",
                        turn_code, turn_side,
                        static_cast<double>(clean_f(turn_dist_clamped)),
                        static_cast<double>(clean_f(turn_ang)))) {
            return;
        }
    } else {
        if (!jb.append_lit("\"turn\":null,")) return;
    }
    if (sharp.found) {
        if (!jb.appendf("\"sharp\":{\"dir\":%d,\"ang\":%.1f,\"dist_m\":%.1f},",
                        sharp.dir, static_cast<double>(clean_f(sharp.ang)),
                        static_cast<double>(clean_f(sharp.dist_m)))) {
            return;
        }
    } else {
        if (!jb.append_lit("\"sharp\":null,")) return;
    }
    if (!jb.appendf("\"ahead\":{\"x\":%.1f,\"y\":%.1f,\"z\":%.1f,\"dist_m\":%.1f},\"pts\":[",
                    static_cast<double>(clean_f(ahead_pt.x)), static_cast<double>(clean_f(ahead_pt.y)),
                    static_cast<double>(clean_f(ahead_pt.z)), static_cast<double>(clean_f(ahead_dist_m)))) {
        return;
    }

    for (std::size_t i = 0; i < local_pts.size(); ++i) {
        char pt_buf[48] = {};
        const int pn = std::snprintf(pt_buf, sizeof(pt_buf), "%s[%.1f,%.1f]",
                                     i > 0u ? "," : "",
                                     static_cast<double>(clean_f(local_pts[i].fwd)),
                                     static_cast<double>(clean_f(local_pts[i].lat)));
        if (pn <= 0 || static_cast<std::size_t>(pn) + 2u >= jb.remaining()) break;
        jb.append_lit(pt_buf);
    }
    if (!jb.append_lit("]}")) return;

    g_state.gcs_last_gps.assign(jb.data(), jb.size());
    g_state.host->emit_event(g_state.host->ctx, sv("fsd:gps"),
                             vise_str_view_t{jb.data(), jb.size()}, VISE_EVENT_EMIT_NONE);
}

void emit_mouse_state() noexcept {
    if (!g_state.host || !g_state.host->emit_event) return;
    if (!g_state.panel_open) {
        g_state.prev_lmb = false;
        return;
    }
    HWND fg = ::GetForegroundWindow();
    if (!fg) return;
    DWORD fg_pid = 0;
    ::GetWindowThreadProcessId(fg, &fg_pid);
    if (fg_pid != ::GetCurrentProcessId()) {
        g_state.prev_lmb = false;
        return;
    }
    POINT pt{};
    RECT rc{};
    if (!::GetCursorPos(&pt) || !::ScreenToClient(fg, &pt) || !::GetClientRect(fg, &rc)) return;
    const bool down = (::GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
    const bool click = down && !g_state.prev_lmb;
    g_state.prev_lmb = down;
    char buf[128] = {};
    const int n = std::snprintf(buf, sizeof(buf),
                                "{\"x\":%ld,\"y\":%ld,\"down\":%s,\"click\":%s,\"cw\":%ld,\"ch\":%ld}",
                                static_cast<long>(pt.x), static_cast<long>(pt.y),
                                down ? "true" : "false", click ? "true" : "false",
                                static_cast<long>(rc.right - rc.left), static_cast<long>(rc.bottom - rc.top));
    if (n > 0 && static_cast<std::size_t>(n) < sizeof(buf)) {
        g_state.host->emit_event(g_state.host->ctx, sv("fsd:mouse"),
                                 vise_str_view_t{buf, static_cast<std::size_t>(n)}, VISE_EVENT_EMIT_NONE);
    }
}

inline std::uint64_t pack_xy_f32(float x, float y) noexcept {
    std::uint32_t ux = 0, uy = 0;
    std::memcpy(&ux, &x, 4);
    std::memcpy(&uy, &y, 4);
    return static_cast<std::uint64_t>(ux) | (static_cast<std::uint64_t>(uy) << 32);
}

inline std::uint64_t pack_f32(float v) noexcept {
    std::uint32_t u = 0;
    std::memcpy(&u, &v, 4);
    return static_cast<std::uint64_t>(u);
}

bool query_road_node(float wx, float wy, float wz, int nth, std::int32_t& out_id, float& out_hdg, int& out_lanes) noexcept {
    if (!g_state.host || !g_state.has_natives) return false;
    float hdg = 0.0f;
    std::int32_t lanes = 0;
    vise_native_ctx_v1 ctx{};
    ctx.size = sizeof(ctx);
    ctx.arg_count = 8u;
    ctx.args[0] = pack_xy_f32(wx, wy);
    ctx.args[1] = pack_f32(wz);
    ctx.args[2] = static_cast<std::uint64_t>(static_cast<std::uint32_t>(nth));
    ctx.args[3] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(&hdg));
    ctx.args[4] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(&lanes));
    ctx.args[5] = 1u;
    ctx.args[6] = pack_f32(3.0f);
    ctx.args[7] = 0u;
    if (g_state.host->invoke_native(g_state.host->ctx, kGetNthClosestVehNodeIdWithHeadingNative, &ctx) != VISE_OK ||
        ctx.return_count < 1u) {
        return false;
    }
    const std::int32_t id = static_cast<std::int32_t>(ctx.returns[0]);
    if (id == -1 || (id & 0xFFFF) == 0xFFFF) return false;
    if (!std::isfinite(hdg)) hdg = 0.0f;
    out_id = id;
    out_hdg = hdg;
    out_lanes = (lanes >= 1 && lanes <= 8) ? static_cast<int>(lanes) : 2;
    return true;
}

bool query_road_node_pos_ptr(std::int32_t id, float probe_x, float probe_y, float out_pos[3]) noexcept {
    if (!g_state.host || !g_state.has_natives) return false;
    alignas(16) float buf[8] = {};
    vise_native_ctx_v1 ctx{};
    ctx.size = sizeof(ctx);
    ctx.arg_count = 2u;
    ctx.args[0] = static_cast<std::uint64_t>(static_cast<std::uint32_t>(id));
    ctx.args[1] = static_cast<std::uint64_t>(reinterpret_cast<std::uintptr_t>(buf));
    if (g_state.host->invoke_native(g_state.host->ctx, kGetVehNodePosNative, &ctx) != VISE_OK) return false;
    if (!finite3(buf, 80000.0f) || (std::fabs(buf[0]) < 0.05f && std::fabs(buf[1]) < 0.05f)) return false;
    if (std::hypot(buf[0] - probe_x, buf[1] - probe_y) > 45.0f) return false;
    out_pos[0] = buf[0];
    out_pos[1] = buf[1];
    out_pos[2] = buf[2];
    return true;
}

void update_and_emit_roads(double dt, const float my_pos[3], const float my_right[2], const float my_fwd[2]) noexcept {
    if (!g_state.host || !g_state.host->emit_event || !g_state.has_natives) return;

    // Emit real road lane count + signed ego lateral offset from carriageway center.
    g_state.road_acc += dt;
    const float moved = g_state.road_has_last ? std::hypot(my_pos[0] - g_state.road_last_x, my_pos[1] - g_state.road_last_y) : 999.0f;
    if (g_state.road_acc >= kRoadProbeMinIntervalSec || moved >= 3.0f) {
        g_state.road_acc = 0.0;
        g_state.road_last_x = my_pos[0];
        g_state.road_last_y = my_pos[1];
        g_state.road_has_last = true;

        std::int32_t cur_id = -1;
        float cur_hdg = 0.0f;
        int cur_lanes = 0;
        const float cx = my_pos[0] + my_fwd[0] * 4.0f;
        const float cy = my_pos[1] + my_fwd[1] * 4.0f;
        if (query_road_node(cx, cy, my_pos[2], 1, cur_id, cur_hdg, cur_lanes) && cur_lanes >= 1 && cur_lanes <= 6) {
            const int clamped_lanes = std::clamp(cur_lanes, 1, 3);
            if (clamped_lanes == g_state.road_my_lanes) {
                g_state.road_lanes_cand = clamped_lanes;
                g_state.road_lanes_streak = 0;
            } else if (clamped_lanes == g_state.road_lanes_cand) {
                ++g_state.road_lanes_streak;
                if (g_state.road_lanes_streak >= 6) {
                    g_state.road_my_lanes = clamped_lanes;
                    g_state.road_lanes_streak = 0;
                    char lbuf[96] = {};
                    std::snprintf(lbuf, sizeof(lbuf), "fsd-radar: road lanes=%d (confirmed)", clamped_lanes);
                    log_msg(g_state.host, VISE_LOG_INFO, lbuf);
                }
            } else {
                g_state.road_lanes_cand = clamped_lanes;
                g_state.road_lanes_streak = 1;
            }
            float np[3] = {};
            if (query_road_node_pos_ptr(cur_id, cx, cy, np) && std::fabs(np[2] - my_pos[2]) <= 4.5f) {
                // Signed offset of ego car from road node center (+ = right lane, - = left lane).
                const float el = (my_pos[0] - np[0]) * my_right[0] + (my_pos[1] - np[1]) * my_right[1];
                g_state.road_ego_lat = std::clamp(el, -12.0f, 12.0f);
                g_state.road_ego_lat_ok = true;
            } else {
                g_state.road_ego_lat_ok = false;
            }
        }
        if (!g_state.road_probe_logged) {
            g_state.road_probe_logged = true;
            char lbuf[128] = {};
            std::snprintf(lbuf, sizeof(lbuf), "fsd-radar: lane count active (lanes=%d ego_lat=%.2f ok=%d)",
                          g_state.road_my_lanes, static_cast<double>(g_state.road_ego_lat),
                          g_state.road_ego_lat_ok ? 1 : 0);
            log_msg(g_state.host, VISE_LOG_INFO, lbuf);
        }
    }

    char raw_json[96] = {};
    const int n = std::snprintf(raw_json, sizeof(raw_json),
                                "{\"ok\":true,\"lanes\":%d,\"ego_lat\":%.2f,\"lat_ok\":%s,\"segs\":[]}",
                                g_state.road_my_lanes,
                                static_cast<double>(clean_f(g_state.road_ego_lat)),
                                g_state.road_ego_lat_ok ? "true" : "false");
    if (n > 0 && static_cast<std::size_t>(n) < sizeof(raw_json)) {
        g_state.host->emit_event(g_state.host->ctx, sv("fsd:roads"),
                                 vise_str_view_t{raw_json, static_cast<std::size_t>(n)}, VISE_EVENT_EMIT_NONE);
    }
}

void scan_vehicles(double dt) noexcept {
    if (!g_state.ready) {
        if (!resolve_game_image(g_state.host, g_state.base)) return;
        g_state.ready = true;
        char buf[160] = {};
        std::snprintf(buf, sizeof(buf), "fsd-radar: ready (build 1.0.2.1, hook-free, npc_blinkers=%s, gps=direct)",
                      (g_state.script_handle_fn && g_state.has_natives) ? "yes" : "no");
        log_msg(g_state.host, VISE_LOG_INFO, buf);
    }

    std::uintptr_t my_veh = 0;
    if (!read_val(g_state.base + kCurrentVehicleRva, my_veh) || my_veh < 0x10000u) {
        if (g_state.logged_in_veh) {
            g_state.logged_in_veh = false;
            g_state.prev.clear();
            g_state.ent_dims.clear();
            g_state.ent_is_water.clear();
            g_state.boat_filter_log_at = 0.0;
            g_state.road_has_last = false;
            g_state.road_acc = 1.0;
            g_state.gps.valid = false;
            g_state.gps.instr_ok = false;
            g_state.gps.slot = -1;
            g_state.gps.geom_sig = 0;
            g_state.gps.instr_sig = 0;
            g_state.gps.tear_hold = 0;
            if (!g_state.gps.sent_exit_clear) {
                g_state.gps.sent_exit_clear = true;
                g_state.gcs_last_radar.clear();
                emit_gps_inactive(false);
                push_gcs_state(false);
            }
        }
        return;
    }

    PoolInfo pool{};
    if (!read_pool(g_state.base, kVehiclePoolRva, pool, true) || my_veh < pool.storage) {
        if (!g_state.logged_bad_veh_pool) {
            g_state.logged_bad_veh_pool = true;
            log_msg(g_state.host, VISE_LOG_WARN,
                    "fsd-radar: vehicle pool header failed strict 1.0.2.1 check (stride=0x100, mask=0x1FFFF, places<=16384)");
        }
        return;
    }
    const std::uintptr_t my_off = my_veh - pool.storage;
    if ((my_off % pool.size) != 0 || (my_off / pool.size) >= pool.count) return;

    std::uintptr_t my_vt = 0;
    float my_pos[3] = {}, my_right[2] = {}, my_fwd[2] = {}, my_fwd_slope = 0.0f;
    std::uint32_t my_id = 0;
    if (!read_val(my_veh, my_vt) || my_vt < 0x10000u || !unpack_position(my_veh, my_pos) ||
        !read_basis_2d(my_veh, my_right, my_fwd, my_fwd_slope) || !read_val(my_veh + kEntityIdOff, my_id)) {
        return;
    }

    g_state.logged_in_veh = true;
    ++g_state.frame_stamp;
    g_state.scan_clock += dt;
    const double now = g_state.scan_clock;

    // Emit direct GPS route feed even if vehicle pool flags/buffer read fails momentarily.
    update_and_emit_gps(my_pos, my_right, my_fwd);
    update_and_emit_roads(dt, my_pos, my_right, my_fwd);

    g_state.flags_buf.resize(pool.count);
    if (!read_mem(pool.flags, g_state.flags_buf.data(), static_cast<std::size_t>(pool.count) * 4u)) return;

    const std::size_t pool_bytes = static_cast<std::size_t>(pool.count) * static_cast<std::size_t>(pool.size);
    g_state.veh_pool_buf.resize(pool_bytes);
    const std::size_t ok_chunks = radar_math::read_chunks(
        pool.storage, g_state.veh_pool_buf.data(), pool_bytes, radar_math::kPoolReadChunkBytes,
        [](std::uintptr_t src, std::uint8_t* dst, std::size_t n) noexcept { return read_mem(src, dst, n); });
    if (ok_chunks == 0u) return;

    int dim_lookups_left = kMaxDimLookupsPerScan;
    int count = 0;
    const float my_spd_raw = update_speed(my_id, my_veh, my_pos, now);
    const float my_speed = my_spd_raw >= 0.0f ? my_spd_raw : 0.0f;
    const VehDims my_dims = get_vehicle_dims(my_id, my_veh, dim_lookups_left);

    std::uintptr_t ahead_ent = 0, left_ent = 0, right_ent = 0;
    float ahead_dist = kFar, ahead_gap = kFar, ahead_len = kDefaultHalfLenM * 2.0f, ahead_wid = kDefaultHalfWidM * 2.0f, ahead_speed = -1.0f;
    int ahead_dir = 0, ahead_blinker = 0;
    float behind_dist = kFar, behind_gap = kFar;
    float left_ent_dist = kFar, left_ent_speed = -1.0f, left_oncoming_dist = kFar, left_oncoming_gap = kFar, left_oncoming_speed = -1.0f;
    float left_ahead_dist = kFar, left_ahead_gap = kFar, left_ahead_speed = -1.0f;
    int left_side_blocked = 0, left_blinker = 0, left_cross = 0;
    float right_ent_dist = kFar, right_ent_speed = -1.0f, right_oncoming_dist = kFar, right_oncoming_gap = kFar, right_oncoming_speed = -1.0f;
    float right_ahead_dist = kFar, right_ahead_gap = kFar, right_ahead_speed = -1.0f;
    int right_side_blocked = 0, right_blinker = 0, right_cross = 0;

    std::vector<VisCar> vis;
    vis.reserve(64);
    std::vector<VehFootprint> veh_boxes;
    veh_boxes.reserve(64);

    const bool boat_mode = g_state.is_boat;
    int boat_kind_lookups_left = boat_mode ? kMaxBoatKindLookupsPerScan : 0;
    int boat_filtered_cnt = 0;
    int boat_pending_cnt = 0;
    const float eff_max_r = boat_mode ? kBoatMaxRadiusM : kMaxRadiusM;
    const float max_r2 = eff_max_r * eff_max_r;
    const float vis_min_fwd = boat_mode ? kBoatVisMinFwdM : kVisMinFwdM;
    const float vis_max_fwd = boat_mode ? kBoatVisMaxFwdM : kVisMaxFwdM;
    const float vis_max_lat = boat_mode ? kBoatVisMaxAbsLatM : kVisMaxAbsLatM;
    const std::size_t max_vis = boat_mode ? kBoatMaxVis : kMaxVisCars;
    for (std::uint32_t i = 0; i < pool.count; ++i) {
        if (!slot_used(g_state.flags_buf[i], pool.mask)) continue;
        const std::uintptr_t ent = pool.storage + static_cast<std::uintptr_t>(i) * pool.size;
        if (ent == my_veh) continue;
        const std::uint8_t* slot = g_state.veh_pool_buf.data() + static_cast<std::size_t>(i) * pool.size;
        std::uintptr_t vt = 0;
        std::memcpy(&vt, slot, sizeof(vt));
        if (vt < 0x10000u) continue;
        float pos[3] = {};
        if (!radar_math::unpack_sector_pos(slot + kEntityPositionOff, pos)) continue;
        const float dx = pos[0] - my_pos[0];
        const float dy = pos[1] - my_pos[1];
        const float dz = pos[2] - my_pos[2];
        const float d2 = dx * dx + dy * dy;
        if (d2 > max_r2 || d2 < 0.25f) continue;
        const float fwd = dx * my_fwd[0] + dy * my_fwd[1];
        const float lat = dx * my_right[0] + dy * my_right[1];
        // Pitch-compensated vertical delta eliminates overpass/underpass phantom radar hits.
        const float dz_rel = dz - fwd * my_fwd_slope;
        const float max_dz = boat_mode ? kBoatMaxDzM : ((std::fabs(fwd) > kMaxDzFarDistM) ? kMaxDzFarM : kMaxDzNearM);
        if (std::fabs(dz_rel) > max_dz) continue;
        std::uint32_t eid = 0;
        std::memcpy(&eid, slot + kEntityIdOff, sizeof(eid));
        if (eid == 0u) continue;

        const float spd = update_speed(eid, ent, pos, now);
        float other_fwd[2] = {};
        int dir = 0;
        float dot_f = 1.0f, dot_r = 0.0f;
        if (radar_math::read_fwd_from_slot(slot, pool.size, kEntityForwardOff, other_fwd)) {
            const float dot = other_fwd[0] * my_fwd[0] + other_fwd[1] * my_fwd[1];
            dot_f = std::fabs(dot);
            dot_r = std::fabs(other_fwd[0] * my_right[0] + other_fwd[1] * my_right[1]);
            if (dot >= 0.35f) dir = 1;
            else if (dot <= -0.35f) dir = -1;
        }
        ++count;

        VehDims o_dims{ent, kDefaultHalfLenM, kDefaultHalfWidM, false, g_state.frame_stamp};
        if (std::fabs(lat) <= 6.0f && fwd >= -20.0f && fwd <= 200.0f) {
            o_dims = get_vehicle_dims(eid, ent, dim_lookups_left);
        } else {
            // Reuse already-cached real dimensions for outer visual lanes without spending native lookups.
            auto dit = g_state.ent_dims.find(eid);
            if (dit != g_state.ent_dims.end() && dit->second.ent == ent) {
                dit->second.stamp = g_state.frame_stamp;
                o_dims = dit->second;
            }
        }
        const float o_hl_proj = o_dims.half_len * dot_f + o_dims.half_wid * dot_r;
        const float o_hw_proj = o_dims.half_wid * dot_f + o_dims.half_len * dot_r;
        const float my_lane_w = (dir != 0)
            ? std::clamp(my_dims.half_wid + std::min(o_hw_proj, 1.85f) - 0.55f, kMyLaneHalfW, 2.15f)
            : kMyLaneHalfW;
        const float rear_gap = std::max(0.0f, -fwd - my_dims.half_len - o_hl_proj);
        const float front_gap = std::max(0.0f, fwd - my_dims.half_len - o_hl_proj);

        if (std::fabs(lat) <= my_lane_w && fwd >= 2.0f && fwd <= 75.0f && front_gap < ahead_gap) {
            ahead_ent = ent; ahead_dist = fwd; ahead_gap = front_gap;
            ahead_len = o_dims.half_len * 2.0f; ahead_wid = o_dims.half_wid * 2.0f;
            ahead_speed = spd; ahead_dir = dir;
        }
        if (std::fabs(lat) <= std::max(kBehindHalfW, my_dims.half_wid + o_dims.half_wid) && fwd <= -1.2f && rear_gap <= 14.0f) {
            if (rear_gap < behind_gap) { behind_dist = -fwd; behind_gap = rear_gap; }
        }
        const float rear_margin = (dir == 1 && fwd < 0.0f && spd > my_speed + 2.0f)
            ? std::clamp(4.0f + (spd - my_speed) * 2.2f, 4.0f, 35.0f)
            : 4.0f;

        if (lat >= -kSideOuterW && lat <= -kSideInnerW) {
            if ((fwd + o_hl_proj) >= -(my_dims.half_len + rear_margin) && (fwd - o_hl_proj) <= (my_dims.half_len + 18.0f))
                left_side_blocked = 1;
            if (dir == 1 && fwd >= -6.0f && fwd <= 48.0f && std::fabs(fwd) < left_ent_dist) {
                left_ent_dist = std::fabs(fwd); left_ent = ent; left_ent_speed = spd;
            }
            if (dir == -1 && lat >= -kOncomingOuterW && fwd >= 0.0f && fwd <= 200.0f && front_gap < left_oncoming_gap) {
                left_oncoming_dist = fwd; left_oncoming_gap = front_gap; left_oncoming_speed = spd;
            } else if (dir == 0 && fwd >= -4.0f && fwd <= 35.0f) {
                left_cross = 1;
            } else if (dir == 1 && (fwd - o_hl_proj) > (my_dims.half_len + 18.0f) && fwd <= 64.0f && front_gap < left_ahead_gap) {
                left_ahead_dist = fwd; left_ahead_gap = front_gap; left_ahead_speed = spd;
            }
        }
        if (lat >= kSideInnerW && lat <= kSideOuterW) {
            if ((fwd + o_hl_proj) >= -(my_dims.half_len + rear_margin) && (fwd - o_hl_proj) <= (my_dims.half_len + 18.0f))
                right_side_blocked = 1;
            if (dir == 1 && fwd >= -6.0f && fwd <= 48.0f && std::fabs(fwd) < right_ent_dist) {
                right_ent_dist = std::fabs(fwd); right_ent = ent; right_ent_speed = spd;
            }
            if (dir == -1 && lat <= kOncomingOuterW && fwd >= 0.0f && fwd <= 200.0f && front_gap < right_oncoming_gap) {
                right_oncoming_dist = fwd; right_oncoming_gap = front_gap; right_oncoming_speed = spd;
            } else if (dir == 0 && fwd >= -4.0f && fwd <= 35.0f) {
                right_cross = 1;
            } else if (dir == 1 && (fwd - o_hl_proj) > (my_dims.half_len + 18.0f) && fwd <= 64.0f && front_gap < right_ahead_gap) {
                right_ahead_dist = fwd; right_ahead_gap = front_gap; right_ahead_speed = spd;
            }
        }

        if (fwd >= vis_min_fwd && fwd <= vis_max_fwd && std::fabs(lat) <= vis_max_lat) {
            if (boat_mode) {
                const int wkind = get_is_watercraft(eid, ent, boat_kind_lookups_left);
                if (wkind == 1) {
                    vis.push_back(VisCar{fwd, lat, o_dims.half_wid, o_dims.half_len, dir, 0, 0, ent});
                } else if (wkind == 0) {
                    ++boat_filtered_cnt;
                } else {
                    ++boat_pending_cnt;
                }
            } else {
                vis.push_back(VisCar{fwd, lat, o_dims.half_wid, o_dims.half_len, dir, 0, 0, ent});
            }
        }
        if (fwd >= -8.0f && fwd <= 50.0f && std::fabs(lat) <= 14.0f) {
            veh_boxes.push_back(VehFootprint{fwd, lat, o_hl_proj + 0.35f, o_hw_proj + 0.30f});
        }
    }

    // Deduplicate blinker native queries when a wide vehicle straddles lead and side lanes.
    if (ahead_ent != 0u && ahead_dir == 1) ahead_blinker = read_npc_blinker(ahead_ent);
    if (left_ent != 0u) {
        left_blinker = (left_ent == ahead_ent) ? ahead_blinker : read_npc_blinker(left_ent);
    }
    if (right_ent != 0u) {
        if (right_ent == ahead_ent) right_blinker = ahead_blinker;
        else if (right_ent == left_ent) right_blinker = left_blinker;
        else right_blinker = read_npc_blinker(right_ent);
    }

    // Sort all visible candidates by real distance from ego vehicle and keep the 16 closest,
    // ensuring the tracked lead vehicle is never evicted by dense traffic.
    std::sort(vis.begin(), vis.end(), [](const VisCar& a, const VisCar& b) {
        return (a.fwd * a.fwd + a.lat * a.lat) < (b.fwd * b.fwd + b.lat * b.lat);
    });
    if (vis.size() > max_vis) {
        if (ahead_ent != 0u) {
            auto lead_it = std::find_if(vis.begin() + static_cast<std::ptrdiff_t>(max_vis), vis.end(),
                                        [ahead_ent](const VisCar& c) { return c.ent == ahead_ent; });
            if (lead_it != vis.end()) {
                std::swap(vis[max_vis - 1u], *lead_it);
            }
        }
        vis.resize(max_vis);
    }

    for (auto& c : vis) {
        if (c.ent == ahead_ent && ahead_ent != 0u) { c.is_lead = 1; c.blk = ahead_blinker; }
        else if (c.ent == left_ent && left_ent != 0u) c.blk = left_blinker;
        else if (c.ent == right_ent && right_ent != 0u) c.blk = right_blinker;
    }

    if ((g_state.frame_stamp % 30u) == 0u) {
        for (auto it = g_state.prev.begin(); it != g_state.prev.end();)
            it = (g_state.frame_stamp - it->second.stamp > 20u) ? g_state.prev.erase(it) : std::next(it);
        for (auto it = g_state.ent_dims.begin(); it != g_state.ent_dims.end();)
            it = (g_state.frame_stamp - it->second.stamp > 60u) ? g_state.ent_dims.erase(it) : std::next(it);
        for (auto it = g_state.ent_is_water.begin(); it != g_state.ent_is_water.end();)
            it = (g_state.frame_stamp - it->second.stamp > 60u) ? g_state.ent_is_water.erase(it) : std::next(it);
    }

    if (boat_mode && (boat_filtered_cnt > 0 || boat_pending_cnt > 0) && now >= g_state.boat_filter_log_at) {
        g_state.boat_filter_log_at = now + 5.0;
        char msg[160];
        std::snprintf(msg, sizeof(msg), "fsd-radar: boat_filter kept=%u hidden_land=%d pending=%d cached_models=%u",
                      static_cast<unsigned>(vis.size()), boat_filtered_cnt, boat_pending_cnt,
                      static_cast<unsigned>(g_state.model_is_water.size()));
        log_msg(g_state.host, VISE_LOG_INFO, msg);
    }

    // Read nearby on-foot pedestrians from verified 1.0.2.1 ped pool (zero hooks, zero writes).
    std::vector<VisPed> vis_peds;
    PoolInfo ped_pool{};
    if (read_pool(g_state.base, kPedPoolRva, ped_pool)) {
        g_state.ped_flags_buf.resize(ped_pool.count);
        if (read_mem(ped_pool.flags, g_state.ped_flags_buf.data(), static_cast<std::size_t>(ped_pool.count) * 4u)) {
            if (!g_state.logged_ped_pool) {
                g_state.logged_ped_pool = true;
                char pmsg[96] = {};
                std::snprintf(pmsg, sizeof(pmsg), "fsd-radar: ped pool ready (count=%u stride=%u)", ped_pool.count, ped_pool.size);
                log_msg(g_state.host, VISE_LOG_INFO, pmsg);
            }
            vis_peds.reserve(32);
            const float ped_max_r2 = (kPedMaxFwdM + kPedMaxAbsLatM) * (kPedMaxFwdM + kPedMaxAbsLatM);
            for (std::uint32_t i = 0; i < ped_pool.count; ++i) {
                if (!slot_used(g_state.ped_flags_buf[i], ped_pool.mask)) continue;
                const std::uintptr_t pent = ped_pool.storage + static_cast<std::uintptr_t>(i) * ped_pool.size;
                std::uintptr_t pvt = 0;
                if (!read_val(pent, pvt) || pvt < 0x10000u) continue;
                float ppos[3] = {};
                if (!unpack_position(pent, ppos)) continue;
                const float dx = ppos[0] - my_pos[0];
                const float dy = ppos[1] - my_pos[1];
                const float dz = ppos[2] - my_pos[2];
                const float d2 = dx * dx + dy * dy;
                // Skip player inside ego car and far entities.
                if (d2 < 1.35f * 1.35f || d2 > ped_max_r2) continue;
                const float fwd = dx * my_fwd[0] + dy * my_fwd[1];
                const float lat = dx * my_right[0] + dy * my_right[1];
                if (fwd < kPedMinFwdM || fwd > kPedMaxFwdM || std::fabs(lat) > kPedMaxAbsLatM) continue;
                const float dz_rel = dz - fwd * my_fwd_slope;
                const float max_dz = boat_mode ? kBoatMaxDzM : ((std::fabs(fwd) > kMaxDzFarDistM) ? kMaxDzFarM : kMaxDzNearM);
                if (std::fabs(dz_rel) > max_dz) continue;
                // Skip pedestrians seated inside any nearby vehicle (including ego car footprint).
                if (std::fabs(fwd) <= my_dims.half_len + 0.35f && std::fabs(lat) <= my_dims.half_wid + 0.30f) continue;
                bool in_veh = false;
                for (const auto& vb : veh_boxes) {
                    if (std::fabs(fwd - vb.fwd) <= vb.hl && std::fabs(lat - vb.lat) <= vb.hw) {
                        in_veh = true;
                        break;
                    }
                }
                if (in_veh) continue;
                vis_peds.push_back(VisPed{fwd, lat});
            }
            if (vis_peds.size() > kMaxVisPeds) {
                std::sort(vis_peds.begin(), vis_peds.end(), [](const VisPed& a, const VisPed& b) {
                    return (a.fwd * a.fwd + a.lat * a.lat) < (b.fwd * b.fwd + b.lat * b.lat);
                });
                vis_peds.resize(kMaxVisPeds);
            }
        }
    } else if (!g_state.logged_ped_fail) {
        g_state.logged_ped_fail = true;
        log_msg(g_state.host, VISE_LOG_WARN, "fsd-radar: ped pool unavailable (0x0ABB6918)");
    }

    char json[3584] = {};
    JsonBuf jb(json, sizeof(json));
    if (!jb.appendf(
            "{\"ok\":true,\"n\":%d,\"spd\":%.1f,\"sz\":%d,\"ml\":%.1f,\"mw\":%.1f,"
            "\"ad\":%.1f,\"ag\":%.1f,\"al\":%.1f,\"aw\":%.1f,\"as\":%.1f,\"asd\":%d,\"ab\":%d,"
            "\"bd\":%.1f,\"bg\":%.1f,"
            "\"lsb\":%d,\"lb\":%d,\"ls\":%.1f,\"lod\":%.1f,\"log\":%.1f,\"los\":%.1f,\"lc\":%d,\"lad\":%.1f,\"lag\":%.1f,\"las\":%.1f,"
            "\"rsb\":%d,\"rb\":%d,\"rs\":%.1f,\"rod\":%.1f,\"rog\":%.1f,\"ros\":%.1f,\"rc\":%d,\"rad\":%.1f,\"rag\":%.1f,\"ras\":%.1f,"
            "\"cars\":[",
            count, static_cast<double>(clean_f(my_speed)), g_state.dims_ok ? 1 : 0,
            static_cast<double>(my_dims.half_len * 2.0f), static_cast<double>(my_dims.half_wid * 2.0f),
            static_cast<double>(ahead_dist), static_cast<double>(ahead_gap),
            static_cast<double>(ahead_len), static_cast<double>(ahead_wid),
            static_cast<double>(ahead_speed), ahead_dir, ahead_blinker,
            static_cast<double>(behind_dist), static_cast<double>(behind_gap),
            left_side_blocked, left_blinker, static_cast<double>(left_ent_speed),
            static_cast<double>(left_oncoming_dist), static_cast<double>(left_oncoming_gap),
            static_cast<double>(left_oncoming_speed), left_cross,
            static_cast<double>(left_ahead_dist), static_cast<double>(left_ahead_gap),
            static_cast<double>(left_ahead_speed),
            right_side_blocked, right_blinker, static_cast<double>(right_ent_speed),
            static_cast<double>(right_oncoming_dist), static_cast<double>(right_oncoming_gap),
            static_cast<double>(right_oncoming_speed), right_cross,
            static_cast<double>(right_ahead_dist), static_cast<double>(right_ahead_gap),
            static_cast<double>(right_ahead_speed))) {
        return;
    }

    for (std::size_t i = 0; i < vis.size(); ++i) {
        char cbuf[72] = {};
        const int cn = std::snprintf(cbuf, sizeof(cbuf), "%s[%.1f,%.1f,%.1f,%d,%d,%d,%.1f]",
                                     i > 0u ? "," : "",
                                     static_cast<double>(clean_f(vis[i].fwd)),
                                     static_cast<double>(clean_f(vis[i].lat)),
                                     static_cast<double>(vis[i].hw),
                                     vis[i].dir, vis[i].is_lead, vis[i].blk,
                                     static_cast<double>(vis[i].hl));
        if (cn <= 0 || static_cast<std::size_t>(cn) + 2u >= jb.remaining()) break;
        jb.append_lit(cbuf);
    }
    if (!jb.append_lit("],\"peds\":[")) return;
    for (std::size_t i = 0; i < vis_peds.size(); ++i) {
        char pbuf[40] = {};
        const int pn = std::snprintf(pbuf, sizeof(pbuf), "%s[%.1f,%.1f]",
                                     i > 0u ? "," : "",
                                     static_cast<double>(clean_f(vis_peds[i].fwd)),
                                     static_cast<double>(clean_f(vis_peds[i].lat)));
        if (pn <= 0 || static_cast<std::size_t>(pn) + 2u >= jb.remaining()) break;
        jb.append_lit(pbuf);
    }
    if (!jb.append_lit("]}")) return;

    if (g_state.host && g_state.host->emit_event) {
        g_state.gcs_last_radar.assign(jb.data(), jb.size());
        g_state.host->emit_event(g_state.host->ctx, sv("fsd:radar"),
                                 vise_str_view_t{jb.data(), jb.size()}, VISE_EVENT_EMIT_NONE);
    }
    push_gcs_state(true);
}

void VISE_CALL on_hud_event(void* /*user*/, vise_str_view_t /*name*/, vise_str_view_t payload) noexcept {
    if (!payload.data || payload.len == 0u || payload.len > kGcsMaxCachedJsonBytes) return;
    std::string s(payload.data, payload.len);
    if (radar_math::is_single_line_json_obj(s, kGcsMaxCachedJsonBytes)) {
        g_state.is_boat = (s.find("\"kind\":3") != std::string::npos) ||
                          (s.find("\"kind\": 3") != std::string::npos);
        g_state.gcs_last_hud = std::move(s);
    }
}

void VISE_CALL on_cmd_event(void* /*user*/, vise_str_view_t /*name*/, vise_str_view_t payload) noexcept {
    if (!payload.data || payload.len == 0) return;
    std::string s(payload.data, payload.len);
    if (s.find("\"panel_state\"") != std::string::npos) {
        g_state.panel_open = (s.find("\"open\":true") != std::string::npos) ||
                             (s.find("\"open\": true") != std::string::npos);
    }
}

void VISE_CALL on_tick(void* /*user*/, double dt_seconds) noexcept {
    try {
        if (!g_state.host || !std::isfinite(dt_seconds) || dt_seconds <= 0.0) return;
        ensure_gcs_started();
        poll_gcs_bridge(dt_seconds);
        g_state.mouse_acc += dt_seconds;
        if (g_state.mouse_acc >= kMouseIntervalSec) {
            g_state.mouse_acc = 0.0;
            emit_mouse_state();
        }
        g_state.emit_acc += dt_seconds;
        if (g_state.emit_acc < kEmitIntervalSec) return;
        const double scan_dt = g_state.emit_acc;
        g_state.emit_acc = 0.0;
        scan_vehicles(scan_dt);
    } catch (...) {}
}

} // namespace

VISE_PLUGIN_ENTRY(const vise_host_api_v1* host, vise_plugin_info_v1* info) {
    try {
        if (!host || !info || host->abi_major != VISE_ABI_MAJOR || host->abi_minor < 3 ||
            host->size < kMinHostSize) {
            return VISE_ERR_ABI_MISMATCH;
        }
        if (g_state.host != nullptr) return VISE_ERR_ALREADY_REGISTERED;
        int32_t has_tick = 0;
        if (!host->query_capability ||
            host->query_capability(host->ctx, sv("script_tick"), &has_tick) != VISE_OK || !has_tick) {
            return VISE_ERR_NOT_SUPPORTED;
        }

        info->size = sizeof(vise_plugin_info_v1);
        info->abi_major = VISE_ABI_MAJOR;
        info->abi_minor = 3;
        info->name = sv("fsd-radar");
        info->version = sv("2.0.0");
        info->author = sv("sephirods");

        g_state = State{};
        g_gcs_need_sync.store(false, std::memory_order_release);
        g_state.host = host;

        vise_handle_t th{};
        const vise_status_t st = host->register_tick(host->ctx, &on_tick, nullptr, &th);
        if (st != VISE_OK) {
            g_state = State{};
            return st;
        }
        g_state.tick_handle = th;
        if (host->subscribe_event) {
            host->subscribe_event(host->ctx, sv("fsd:cmd"), &on_cmd_event, nullptr, &g_state.cmd_ev_handle);
            host->subscribe_event(host->ctx, sv("fsd:hud"), &on_hud_event, nullptr, &g_state.hud_ev_handle);
        }
        log_msg(host, VISE_LOG_INFO, "fsd-radar: v2.0.0 loaded (hook-free chunked radar 10 Hz + direct GPS 10 Hz + 0.25s velocity tracker + Glass Car Screen bridge)");
        return VISE_OK;
    } catch (...) {
        g_state = State{};
        return VISE_ERR_INTERNAL;
    }
}

VISE_PLUGIN_SHUTDOWN(const vise_host_api_v1* host) {
    try {
        if (!g_state.host || g_state.host != host) return;
        if (g_state.car_screen) {
            // Stop worker thread explicitly before unload (never from DllMain).
            g_state.car_screen->stop();
            g_state.car_screen.reset();
        }
        if (host->unsubscribe_event && g_state.hud_ev_handle.id) {
            host->unsubscribe_event(host->ctx, g_state.hud_ev_handle);
        }
        if (host->unsubscribe_event && g_state.cmd_ev_handle.id) {
            host->unsubscribe_event(host->ctx, g_state.cmd_ev_handle);
        }
        if (g_state.tick_handle.id && host->unregister_tick) {
            host->unregister_tick(host->ctx, g_state.tick_handle);
        }
        log_msg(host, VISE_LOG_INFO, "fsd-radar: unloaded");
        g_state = State{};
    } catch (...) {
        g_state = State{};
    }
}

#endif // !FSD_RADAR_TEST_ONLY

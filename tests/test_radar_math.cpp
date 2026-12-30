// Offline unit tests for radar_math helpers in plugins/fsd_radar.cpp.
// Compiled directly against the production helpers via -DFSD_RADAR_TEST_ONLY.
// No Win32/game/VISE runtime required.

#define FSD_RADAR_TEST_ONLY
#include "../plugins/fsd_radar.cpp"

#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <vector>

namespace {

void test_image_identity() {
    using radar_math::supported_image;
    constexpr auto ts = 0x6AF783D4u;
    constexpr auto native = 0x0B073000ull;
    assert(supported_image("1.0.2.1", 7, ts, native));
    assert(!supported_image("1.0.2.2", 7, ts, native));
    assert(!supported_image("1.0.2.1", 7, ts + 1, native));
    assert(!supported_image(nullptr, 0, ts, native));
    assert(!supported_image("1.0.2.1", 7, 0, native));
    assert(!supported_image("1.0.2.1", 7, ts, native - 0x1000));
    assert(supported_image("1.0.2.1", 7, ts, 0x0B06D000ull));
    assert(supported_image(nullptr, 0, 0, 0x0B06D000ull));
    assert(supported_image("1.0.2.1", 7, 0, 0));
    assert(!supported_image(nullptr, 0, 0, 0));
    std::puts("[PASS] image identity");
}

bool approx(double a, double b, double eps = 1e-3) {
    return std::fabs(a - b) <= eps;
}

void test_pool_header_validation() {
    radar_math::RawPoolHeader h{};
    h.storage = 0x10000000u;
    h.stride = 0x100u;
    h.places = 512u;
    h.used = 40u;
    h.flags = 0x20000000u;
    h.mask = 0x1FFFFu;

    assert(radar_math::validate_pool_header(h, true));
    assert(radar_math::validate_pool_header(h, false));

    // Strict vehicle checks
    auto bad_stride = h;
    bad_stride.stride = 0x120u;
    assert(!radar_math::validate_pool_header(bad_stride, true));
    assert(radar_math::validate_pool_header(bad_stride, false));

    auto bad_mask = h;
    bad_mask.mask = 0xFFFFu;
    assert(!radar_math::validate_pool_header(bad_mask, true));
    assert(radar_math::validate_pool_header(bad_mask, false));

    auto bad_places = h;
    bad_places.places = 16385u;
    assert(!radar_math::validate_pool_header(bad_places, true));
    assert(radar_math::validate_pool_header(bad_places, false));

    // Overflow & null pointer checks
    auto overflow = h;
    overflow.storage = std::numeric_limits<std::uintptr_t>::max() - 0x200u;
    overflow.places = 8u;
    assert(!radar_math::validate_pool_header(overflow, true));

    auto flags_overflow = h;
    flags_overflow.flags = std::numeric_limits<std::uintptr_t>::max() - 16u;
    flags_overflow.places = 16u;
    assert(!radar_math::validate_pool_header(flags_overflow, true));

    auto zero_places = h;
    zero_places.places = 0u;
    assert(!radar_math::validate_pool_header(zero_places, true));
    assert(!radar_math::validate_pool_header(zero_places, false));

    auto low_ptr = h;
    low_ptr.storage = 0x1000u;
    assert(!radar_math::validate_pool_header(low_ptr, true));
    std::puts("[PASS] validate_pool_header");
}

void test_chunked_reads() {
    constexpr std::size_t kTotal = 0x2800u; // 2.5 chunks of 4 KB
    constexpr std::uintptr_t kBase = 0x40000000u;
    std::vector<std::uint8_t> src(kTotal);
    for (std::size_t i = 0; i < kTotal; ++i) src[i] = static_cast<std::uint8_t>((i * 31u + 7u) & 0xFFu);

    std::vector<std::uint8_t> dst(kTotal, 0xAAu);
    int calls = 0;
    // Simulate unreadable middle chunk [0x1000, 0x2000)
    const std::size_t ok = radar_math::read_chunks(
        kBase, dst.data(), kTotal, radar_math::kPoolReadChunkBytes,
        [&](std::uintptr_t addr, std::uint8_t* out, std::size_t n) {
            ++calls;
            const std::size_t off = addr - kBase;
            if (off == 0x1000u) return false;
            std::memcpy(out, src.data() + off, n);
            return true;
        });

    assert(calls == 3);
    assert(ok == 2u);
    for (std::size_t i = 0; i < 0x1000u; ++i) assert(dst[i] == src[i]);
    for (std::size_t i = 0x1000u; i < 0x2000u; ++i) assert(dst[i] == 0u);
    for (std::size_t i = 0x2000u; i < kTotal; ++i) assert(dst[i] == src[i]);

    // Address wraparound guard
    std::vector<std::uint8_t> wrap_dst(64u, 0x55u);
    const std::size_t wrap_ok = radar_math::read_chunks(
        std::numeric_limits<std::uintptr_t>::max() - 16u, wrap_dst.data(), wrap_dst.size(), 32u,
        [](std::uintptr_t, std::uint8_t*, std::size_t) { return true; });
    assert(wrap_ok == 0u);
    assert(wrap_dst[0] == 0u);
    std::puts("[PASS] read_chunks");
}

void test_sector_position_unpack() {
    auto make_raw = [](float x, float y, float z, std::int16_t sx, std::int16_t sy, std::uint8_t out[16]) {
        std::memcpy(out + 0, &x, 4);
        std::memcpy(out + 4, &y, 4);
        std::memcpy(out + 8, &z, 4);
        std::memcpy(out + 12, &sx, 2);
        std::memcpy(out + 14, &sy, 2);
    };

    std::uint8_t raw[16] = {};
    float pos[3] = {};

    // Positive + negative sectors
    make_raw(3.5f, -4.25f, 12.75f, 100, -50, raw);
    assert(radar_math::unpack_sector_pos(raw, pos));
    assert(approx(pos[0], 3203.5));
    assert(approx(pos[1], -1604.25));
    assert(approx(pos[2], 12.75));

    // NaN rejected
    make_raw(std::numeric_limits<float>::quiet_NaN(), 0.0f, 0.0f, 0, 0, raw);
    assert(!radar_math::unpack_sector_pos(raw, pos));

    // Out-of-bounds rejected
    make_raw(0.0f, 0.0f, 0.0f, 3000, 0, raw); // 96000 > 80000
    assert(!radar_math::unpack_sector_pos(raw, pos));
    std::puts("[PASS] unpack_sector_pos");
}

void test_velocity_tracker() {
    radar_math::VelocityTracker tr{};
    float spd = 0.0f;

    // 10 Hz updates moving at constant 20 m/s along +X, then verify no early bogus emission
    assert(!tr.update(0.0, 0.0, 0.0, spd) && spd < 0.0f);
    assert(!tr.update(0.10, 2.0, 0.0, spd) && spd < 0.0f);
    assert(!tr.update(0.20, 4.0, 0.0, spd) && spd < 0.0f);
    assert(tr.update(0.30, 6.0, 0.0, spd));
    assert(approx(spd, 20.0, 1e-2));
    assert(approx(tr.vx, 20.0, 1e-2));
    assert(approx(tr.vy, 0.0, 1e-2));

    // Simulated far-entity coarse step jitter (moves 0 m at t=0.40, jumps 4 m at t=0.50)
    // Window >=0.25 s averages smoothly instead of oscillating 0 <-> 40 m/s!
    assert(tr.update(0.40, 6.0, 0.0, spd));
    assert(approx(spd, 15.0, 1e-2)); // 6 m / 0.40 s
    assert(tr.update(0.50, 10.0, 0.0, spd));
    assert(approx(spd, 20.0, 1e-2)); // 10 m / 0.50 s

    // Hitch of 0.5 s still computes average speed cleanly (since <= 1.0 s)
    assert(tr.update(1.00, 20.0, 0.0, spd));
    assert(approx(spd, 20.0, 1e-2)); // (20-6)/(1.0-0.3)

    // Teleport (> 140*dt + 3 m) resets cleanly
    assert(!tr.update(1.10, 500.0, 0.0, spd) && spd < 0.0f);

    // Re-acquires after >= 0.25 s moving along +Y at 10 m/s
    assert(!tr.update(1.20, 500.0, 1.0, spd));
    assert(tr.update(1.40, 500.0, 3.0, spd));
    assert(approx(spd, 10.0, 1e-2));
    assert(approx(tr.vy, 10.0, 1e-2));

    // Stale gap (> 1.0 s) resets cleanly
    assert(!tr.update(3.00, 500.0, 19.0, spd) && spd < 0.0f);

    // Backwards clock resets cleanly
    assert(!tr.update(2.50, 500.0, 19.0, spd) && spd < 0.0f);
    std::puts("[PASS] VelocityTracker");
}

void test_slot_basis_and_wrong_way_projection() {
    std::uint8_t slot[0x100] = {};
    const float fwd[3] = {0.0f, 1.5f, 0.0f}; // slightly unnormalized +Y within |v| <= 2.0 sanity bound
    std::memcpy(slot + 0x50, fwd, sizeof(fwd));
    float f2[2] = {};
    assert(radar_math::read_fwd_from_slot(slot, sizeof(slot), 0x50, f2));
    assert(approx(f2[0], 0.0));
    assert(approx(f2[1], 1.0));
    // Sanity bound rejects bogus vector (> 2.0)
    const float bad_fwd[3] = {0.0f, 3.0f, 0.0f};
    std::memcpy(slot + 0x50, bad_fwd, sizeof(bad_fwd));
    assert(!radar_math::read_fwd_from_slot(slot, sizeof(slot), 0x50, f2));
    // Bounds check rejects out-of-range offset
    assert(!radar_math::read_fwd_from_slot(slot, sizeof(slot), 0xF8, f2));

    // Route folds back on itself: segment 0..1 goes +X (wrong way), segment 2..3 goes -X (right way).
    std::vector<radar_math::Vec3> pts = {
        {0.0f, 0.0f, 0.0f},
        {100.0f, 0.0f, 0.0f},
        {100.0f, 4.0f, 0.0f},
        {0.0f, 4.0f, 0.0f},
    };
    std::vector<float> cum_s = {0.0f, 100.0f, 104.0f, 204.0f};
    const radar_math::Vec3 car{50.0f, 1.0f, 0.0f};
    const float heading_neg_x[2] = {-1.0f, 0.0f};

    float s = 0.0f, off = 0.0f;
    // Without heading, closer segment (y=0, dist 1 m) wins.
    assert(radar_math::project_on_route(pts, cum_s, car, nullptr, s, off));
    assert(approx(s, 50.0, 1e-2));
    assert(approx(off, 1.0, 1e-2));

    // With heading -X, wrong-way +25 m penalty picks the matching return branch (y=4, true off=3 m).
    assert(radar_math::project_on_route(pts, cum_s, car, heading_neg_x, s, off));
    assert(approx(s, 154.0, 1e-2));
    assert(approx(off, 3.0, 1e-2));
    std::puts("[PASS] slot_basis & project_on_route");
}

} // namespace

int main() {
    test_image_identity();
    test_pool_header_validation();
    test_chunked_reads();
    test_sector_position_unpack();
    test_velocity_tracker();
    test_slot_basis_and_wrong_way_projection();
    std::puts("ALL RADAR MATH TESTS PASSED");
    return 0;
}

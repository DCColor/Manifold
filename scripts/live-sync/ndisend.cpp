// ndisend <video.uyvy 640x360> <audio.f32 stereo> <rate N> <rate D> <name>
// Sends a sync clip as a 1920x1080 NDI source, looped, until SIGTERM. Sound and picture carry timecodes on one clock.
#include <atomic>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstddef>   // before the NDI headers, which use NULL
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <Processing.NDI.Lib.h>

static std::atomic<bool> on{true};

static std::vector<uint8_t> load(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", path); exit(1); }
    fseek(f, 0, SEEK_END); const long n = ftell(f); rewind(f);
    std::vector<uint8_t> b((size_t)n);
    if (fread(b.data(), 1, b.size(), f) != b.size()) { fprintf(stderr, "short read of %s\n", path); exit(1); }
    fclose(f);
    return b;
}

int main(int argc, char **argv) {
    if (argc != 6) { fprintf(stderr, "usage: ndisend video.uyvy audio.f32 N D name\n"); return 2; }
    signal(SIGTERM, [](int) { on = false; });
    if (!NDIlib_initialize()) return 1;
    const auto video = load(argv[1]), sound = load(argv[2]);
    const int W = 640, H = 360, K = 3, N = atoi(argv[3]), D = atoi(argv[4]);
    const size_t frameBytes = (size_t)W * H * 2, frames = video.size() / frameBytes;
    const float *pcm = (const float *)sound.data();
    const long have = (long)(sound.size() / 8), loop = llround(frames * 48000.0 * D / N);

    NDIlib_send_create_t create;
    create.p_ndi_name = argv[5]; create.clock_video = true; create.clock_audio = false;
    NDIlib_send_instance_t send = NDIlib_send_create(&create);
    if (!send) return 1;

    std::vector<uint8_t> big(frameBytes * K * K);
    std::vector<float> planar;
    const int64_t t0 = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count() / 100;
    long sent = 0;
    for (long f = 0; on; f++) {
        const long next = llround((f + 1) * 48000.0 * D / N);
        const int n = (int)(next - sent);
        planar.resize((size_t)n * 2);
        for (int i = 0; i < n; i++) {
            const long q = (sent + i) % loop;
            for (int c = 0; c < 2; c++) planar[(size_t)c * n + i] = q < have ? pcm[q * 2 + c] : 0;
        }
        NDIlib_audio_frame_v2_t a;
        a.sample_rate = 48000; a.no_channels = 2; a.no_samples = n; a.p_data = planar.data();
        a.channel_stride_in_bytes = n * 4; a.timecode = t0 + llround(sent * 1e7 / 48000);
        NDIlib_send_send_audio_v2(send, &a);
        sent = next;

        // 3x by repetition: UYVY pairs stay whole.
        const uint8_t *src = video.data() + (size_t)(f % (long)frames) * frameBytes;
        for (int y = 0; y < H; y++) {
            uint32_t *out = (uint32_t *)(big.data() + (size_t)y * K * W * K * 2);
            const uint32_t *in = (const uint32_t *)(src + (size_t)y * W * 2);
            for (int x = 0; x < W / 2; x++) for (int k = 0; k < K; k++) *out++ = in[x];
            for (int k = 1; k < K; k++)
                memcpy(big.data() + ((size_t)y * K + k) * W * K * 2, big.data() + (size_t)y * K * W * K * 2, (size_t)W * K * 2);
        }
        NDIlib_video_frame_v2_t v;
        v.xres = W * K; v.yres = H * K; v.FourCC = NDIlib_FourCC_type_UYVY; v.frame_rate_N = N; v.frame_rate_D = D;
        v.picture_aspect_ratio = 16.f / 9; v.frame_format_type = NDIlib_frame_format_type_progressive;
        v.p_data = big.data(); v.line_stride_in_bytes = W * K * 2; v.timecode = t0 + llround(f * 1e7 * D / N);
        NDIlib_send_send_video_v2(send, &v);
    }
    NDIlib_send_destroy(send); NDIlib_destroy();
}

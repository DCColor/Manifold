// onset <capture prefix>...: reads <prefix>.marks and <prefix>.raw from `capture --audio --marks --luma` (48 kHz, 32-bit, stereo)
// and prints one JSON line each: every beep's start minus its flash on the SDI wire, ms (+ = sound late), on the left channel.
// A beep starts at the half-amplitude point of its 1 kHz tone, less 2.5 ms, half the sync clips' 5 ms edge. Pairs within 450 ms.
// "peak": the loudest 1 kHz found, full scale = 1. Under 0.0005 there is no sound at all ("silent": true).
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

int main(int argc, char **argv) {
    for (int a = 1; a < argc; a++) {
        const std::string prefix = argv[a];
        std::vector<std::pair<long, double>> pictures;   // samples that had arrived with it, mean luma
        long samples = 0; char line[8192];
        FILE *f = fopen((prefix + ".marks").c_str(), "r");
        if (!f) { printf("{\"error\": \"no marks\"}\n"); continue; }
        while (fgets(line, sizeof line, f)) {
            const bool audioOnly = !strncmp(line, "audio-only", 10); long n = 0; double y = 0;
            for (char *t = strtok(line, " \n"); t; t = strtok(nullptr, " \n")) {
                if (t[0] == 'a' && (isdigit(t[1]) || t[1] == '-')) n = atol(t + 1);
                if (t[0] == 'y') y = atof(t + 1);
            }
            if (!audioOnly) pictures.push_back({samples, y});
            samples += std::max(n, 0L);
        }
        fclose(f);
        double top = 0; for (auto &p : pictures) top = std::max(top, p.second);
        std::vector<long> flashes;
        for (size_t k = 1; k < pictures.size(); k++)
            if (top > 200 && pictures[k].second > (64 + top) / 2 && pictures[k - 1].second <= (64 + top) / 2) flashes.push_back(pictures[k].first);

        std::vector<float> level; level.reserve((size_t)samples + 48000);
        std::vector<int32_t> buf(48000 * 2); std::complex<double> turn[48], window[96] = {}, sum = 0;
        for (int k = 0; k < 48; k++) turn[k] = std::polar(1.0, -2 * M_PI * k / 48);
        f = fopen((prefix + ".raw").c_str(), "rb");
        for (size_t got, i = 0; f && (got = fread(buf.data(), 8, 48000, f)) > 0;)
            for (size_t q = 0; q < got; q++, i++) {
                const auto v = turn[i % 48] * (buf[q * 2] / 2147483648.0);
                sum += v - window[i % 96]; window[i % 96] = v; level.push_back((float)(std::abs(sum) / 48));
            }
        if (f) fclose(f);
        float peak = 0; for (float x : level) peak = std::max(peak, x);
        const bool silent = peak < 0.0005f;
        std::vector<long> beeps;
        if (!silent) for (size_t k = 1; k < level.size(); k++)
            if (level[k] > peak / 2 && level[k - 1] <= peak / 2 && (beeps.empty() || (long)k - beeps.back() > 4800)) beeps.push_back((long)k);

        printf("{\"pictures\": %zu, \"flashes\": %zu, \"beeps\": %zu, \"peak\": %.5f, \"silent\": %s, \"ms\": [",
               pictures.size(), flashes.size(), beeps.size(), peak, silent ? "true" : "false");
        bool first = true;
        for (long x : flashes) {
            double best = 1e9;
            for (long b : beeps) { const double d = (b - 47.5 - x) / 48.0 - 2.5; if (std::fabs(d) < std::fabs(best)) best = d; }
            if (std::fabs(best) < 450) { printf("%s%.3f", first ? "" : ", ", best); first = false; }
        }
        puts("]}");
    }
}

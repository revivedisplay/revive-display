// Single-producer ring of interleaved 16-bit stereo frames, addressed by absolute frame position.
//
// The writer (network thread) appends frames; readers address frames by their absolute position
// (0 = first frame ever written), so several readers can read the same span without consuming it.
// A position is valid while Written() - kCapacity <= pos < Written(). No locks, no allocation:
// safe to read from a realtime audio thread.
#pragma once

#include "ReviveAudioProtocol.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>

namespace revive {

class FrameRing {
public:
    static constexpr uint32_t kCapacity = kSampleRate;  // 1 second

    // Only call while no reader or writer is active.
    void Reset() { written_.store(0, std::memory_order_release); }

    uint64_t Written() const { return written_.load(std::memory_order_acquire); }

    void Write(const int16_t* src, uint32_t frames)
    {
        const uint64_t w = written_.load(std::memory_order_relaxed);
        uint32_t done = 0;
        while (done < frames) {
            const uint32_t idx = Index(w + done);
            const uint32_t n = std::min(frames - done, kCapacity - idx);
            std::memcpy(&data_[idx * kChannels], src + done * kChannels, size_t(n) * kBytesPerFrame);
            done += n;
        }
        written_.store(w + frames, std::memory_order_release);
    }

    void Read(uint64_t pos, int16_t* dst, uint32_t frames) const
    {
        uint32_t done = 0;
        while (done < frames) {
            const uint32_t idx = Index(pos + done);
            const uint32_t n = std::min(frames - done, kCapacity - idx);
            std::memcpy(dst + done * kChannels, &data_[idx * kChannels], size_t(n) * kBytesPerFrame);
            done += n;
        }
    }

private:
    static uint32_t Index(uint64_t pos) { return static_cast<uint32_t>(pos % kCapacity); }

    std::array<int16_t, kCapacity * kChannels> data_{};
    std::atomic<uint64_t> written_{0};
};

}  // namespace revive

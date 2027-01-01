// revive-audiod: the iMac side of the Revive Display audio link.
//
// Plays what the Mac sends on the iMac's speakers, and sends the iMac's microphones to the Mac.
// Runs on Revive Display (Linux) and, for development, on any Mac or Linux box.
//
//   revive-audiod                        announce on the local network (broadcast)
//   revive-audiod --to 192.168.1.20      announce to one Mac (also: --to 127.0.0.1 for a one-Mac test)
//   revive-audiod --list                 list audio devices
//   revive-audiod --playback "MacBook" --capture "MacBook"   pick devices by part of their name
//
// Prototype v0.1: no clock-drift compensation (resyncs with a small click when needed).

#include <sys/stat.h>
#include "FrameRing.h"
#include "ReviveAudioProtocol.h"

#include "miniaudio.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <thread>
#include <vector>

using namespace revive;

namespace {

std::atomic<bool> gRunning{true};
void OnSignal(int) { gRunning.store(false); }

struct Options {
    std::string to;        // Mac address for beacons; empty = broadcast
    std::string name = "iMac";
    std::string playback;  // part of the playback device name; empty = default
    std::string capture;   // part of the capture device name; empty = default
    uint32_t latencyMs = 20;
    uint32_t wifiLatencyMs = 120;  // when the Mac is reached over Wi-Fi: packets arrive unevenly, a 45 ms buffer runs dry
    uint32_t micDelayMs = 0;  // hold the microphones back, to match the camera picture (which arrives later)
    bool list = false;
    bool duplex = false;           // --duplex: speakers and microphone as ONE device (one callback, one period)
    bool noMic = false;            // --no-mic: speakers only (diagnosis)
};

bool ContainsNoCase(const std::string& haystack, const std::string& needle)
{
    auto lower = [](std::string s) {
        std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return char(std::tolower(c)); });
        return s;
    };
    return lower(haystack).find(lower(needle)) != std::string::npos;
}

// Never pick our own virtual device: that would feed the Mac's output straight back into itself.
bool IsReviveDevice(const char* name) { return ContainsNoCase(name, "Revive Display"); }

// An HDMI capture card's sound (Cam Link, MS2130 sticks, ...) is the picture source's sound, not a microphone, and it
// stalls and overruns the whole time (2026-12-17: the speakers popped about once a second with it as the microphone).
// "Monitor of ..." is a loop of the speakers. Neither is a default microphone while a real input exists.
bool NotAMicrophone(const char* name)
{
    return ContainsNoCase(name, "Monitor of") || ContainsNoCase(name, "Cam Link") || ContainsNoCase(name, "USB3 Video")
        || ContainsNoCase(name, "Capture") || ContainsNoCase(name, "HDMI");
}

const ma_device_info* PickDevice(ma_device_info* infos, ma_uint32 count, const std::string& filter, bool microphone = false)
{
    if (microphone && filter.empty()) {
        for (ma_uint32 i = 0; i < count; ++i)
            if (!IsReviveDevice(infos[i].name) && !NotAMicrophone(infos[i].name) && infos[i].isDefault) return &infos[i];
        for (ma_uint32 i = 0; i < count; ++i)
            if (!IsReviveDevice(infos[i].name) && !NotAMicrophone(infos[i].name) && !ContainsNoCase(infos[i].name, "Default")
                && !ContainsNoCase(infos[i].name, "Discard") && !ContainsNoCase(infos[i].name, "PipeWire")) return &infos[i];
    }
    for (ma_uint32 i = 0; i < count; ++i) {
        if (IsReviveDevice(infos[i].name)) continue;
        if (!filter.empty() && ContainsNoCase(infos[i].name, filter)) return &infos[i];
    }
    if (!filter.empty()) return nullptr;
    for (ma_uint32 i = 0; i < count; ++i) {
        if (!IsReviveDevice(infos[i].name) && infos[i].isDefault) return &infos[i];
    }
    for (ma_uint32 i = 0; i < count; ++i) {
        if (!IsReviveDevice(infos[i].name)) return &infos[i];
    }
    return nullptr;
}

// True if the Mac's IPv4 address is in the subnet of a Wi-Fi interface (wl*).
bool OverWifi(in_addr mac)
{
    ifaddrs* list = nullptr;
    if (getifaddrs(&list) != 0) return false;
    bool wifi = false;
    for (ifaddrs* i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || !i->ifa_netmask || i->ifa_addr->sa_family != AF_INET) continue;
        const uint32_t a = reinterpret_cast<sockaddr_in*>(i->ifa_addr)->sin_addr.s_addr;
        const uint32_t m = reinterpret_cast<sockaddr_in*>(i->ifa_netmask)->sin_addr.s_addr;
        if ((a & m) == (mac.s_addr & m)) { wifi = std::strncmp(i->ifa_name, "wl", 2) == 0; break; }
    }
    freeifaddrs(list);
    return wifi;
}

struct State {
    int sock = -1;
    std::atomic<uint64_t> mac{0};  // packed address: (IPv4 network order << 16) | port host order

    // Speaker path: network thread writes, audio callback reads.
    FrameRing speakerRing;
    uint64_t speakerReadPos = 0;  // audio thread only
    bool speakerPlaying = false;  // audio thread only
    std::atomic<uint32_t> targetFrames{960};  // set by the main thread (cable or Wi-Fi), read by the audio thread
    // The Mac's sample rate (in its speaker packets) and the one the devices are open at: the iMac plays at
    // exactly the Mac's rate, 44.1 / 48 / 88.2 / 96 kHz (Mike, 2026-12-16: no fixed 48 kHz, no conversion).
    std::atomic<uint32_t> wantRate{kSampleRate}, rate{kSampleRate};
    // Adaptive jitter buffer: the longest gap between two speaker packets in the current window (ns), measured
    // by the receiver; the main loop keeps the buffer just above it (a few ms over a cable, Mike's goal: sound
    // within ~7 ms for music work), and higher for a while after an underrun.
    std::atomic<uint64_t> maxGapNs{0};
    std::atomic<bool> resync{false};          // main thread asks the audio thread to restart playback at the new size

    // Mic path: audio callback collects frames and sends 5 ms packets.
    int16_t micBuffer[kFramesPerPacket * kChannels] = {};
    uint32_t micFill = 0;
    uint32_t micSequence = 0;
    // The microphones go only to a Mac on a direct Thunderbolt or Ethernet cable (Mike, 2026-12-24; they are not
    // encrypted): the one address (IPv4, network order) the main loop found to be on such a cable, 0 = none. A Mac that
    // moves to another address gets nothing until that address has been checked too.
    std::atomic<uint32_t> micOkAddr{0};
    // Mic delay line (--mic-delay-ms): whole 5 ms packets, allocated once at start, used only by the audio thread.
    std::vector<int16_t> micRing;
    uint32_t micRingCap = 0, micRingHead = 0, micRingCount = 0, micDelayPackets = 0;
    uint8_t txBuffer[kMaxPacketBytes] = {};

    std::atomic<uint64_t> speakerPackets{0};
    std::atomic<uint64_t> micPackets{0};
    std::atomic<uint64_t> underruns{0};
    // Underruns where the sound went on within a quarter of a second: real dropouts. The others are the Mac pausing.
    std::atomic<uint64_t> dropouts{0};
    uint64_t framesSinceUnderrun = UINT64_MAX;   // audio thread only; UINT64_MAX: none waiting
    uint32_t fadeInLeft = 0;          // frames of soft start still to go
    // Stopping (SIGTERM: the picture switched to HDMI, the Mac left): fade to silence first. Cutting the sound off
    // mid-waveform was a loud click with the volume up (2026-12-17).
    std::atomic<bool> stopping{false};
    uint32_t fadeOutDone = 0;         // audio thread only
    uint64_t resumeAt = 0;            // speaker ring position at the last gap
};

uint64_t PackAddress(const sockaddr_in& a) { return (uint64_t(a.sin_addr.s_addr) << 16) | ntohs(a.sin_port); }

sockaddr_in UnpackAddress(uint64_t packed)
{
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = uint32_t(packed >> 16);
    a.sin_port = htons(uint16_t(packed & 0xFFFF));
    return a;
}

void SendMicPacket(State& s)
{
    const uint64_t mac = s.mac.load(std::memory_order_acquire);
    if (mac == 0) return;
    if (uint32_t(mac >> 16) != s.micOkAddr.load(std::memory_order_relaxed)) return;   // not (or not yet known to be) on a direct cable
    auto* header = reinterpret_cast<PacketHeader*>(s.txBuffer);
    FillHeader(*header, PacketType::Mic, s.micSequence++, uint16_t(kFramesPerPacket));
    header->reserved = uint16_t(s.rate.load(std::memory_order_relaxed) / 100);
    std::memcpy(s.txBuffer + sizeof(PacketHeader), s.micBuffer, sizeof(s.micBuffer));
    const sockaddr_in to = UnpackAddress(mac);
    sendto(s.sock, s.txBuffer, sizeof(PacketHeader) + sizeof(s.micBuffer), MSG_DONTWAIT,
        reinterpret_cast<const sockaddr*>(&to), sizeof(to));
    s.micPackets.fetch_add(1, std::memory_order_relaxed);
}

// Is the Mac with this address on a direct Thunderbolt or Ethernet cable (no router, no Wi-Fi)? The same question, asked
// of the same program (revive-direct-link), as for the drives and the camera. Main thread only: it starts a program.
extern "C" char** environ;
bool OnDirectCable(in_addr mac)
{
    char text[INET_ADDRSTRLEN] = {};
    if (!inet_ntop(AF_INET, &mac, text, sizeof(text))) return false;
    const char* bin = std::getenv("REVIVE_DIRECT_LINK_BIN");
    if (!bin || !*bin) bin = "/usr/lib/reviveos/revive-direct-link";
    char* const argv[] = {const_cast<char*>(bin), text, nullptr};
    pid_t pid = 0;
    if (posix_spawn(&pid, bin, nullptr, nullptr, argv, environ) != 0) return false;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) { if (errno != EINTR) return false; }
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

constexpr uint32_t kFadeFrames = 144;  // 3 ms at 48 kHz: fade in/out around gaps (no clicks)

void AudioCallback(ma_device* device, void* output, const void* input, ma_uint32 frameCount)
{
    auto& s = *static_cast<State*>(device->pUserData);
    // Speakers and microphones are two separate devices (each calls this with only its own side): as one duplex
    // device, a stalled microphone side held up the speakers, which then repeated a few ms over and over (a
    // 750/1500 Hz "beep" for ~1.5 s, 2026-12-16, recorded on Home).
    if (output) {

        // Speakers: play from the jitter buffer, kept about targetFrames behind the newest audio.
        auto* out = static_cast<int16_t*>(output);
        const uint64_t written = s.speakerRing.Written();
        uint64_t available = written > s.speakerReadPos ? written - s.speakerReadPos : 0;
        const uint32_t target = s.targetFrames.load(std::memory_order_relaxed);
        if (s.resync.exchange(false, std::memory_order_acq_rel) && s.speakerPlaying) {
            s.speakerPlaying = false;  // buffer size changed: start again once `target` frames are in (one short pause)
            s.resumeAt = written;
        }

        // Start (again) only once fresh audio has come in since the last gap: the frames still in the ring are
        // old (from before the Mac paused) and replaying them made a stuttering buzz after every stop.
        if (!s.speakerPlaying && written >= s.resumeAt + target) {
            s.speakerPlaying = true;
            if (s.framesSinceUnderrun < s.rate.load(std::memory_order_relaxed) / 4) s.dropouts.fetch_add(1, std::memory_order_relaxed);
            s.framesSinceUnderrun = UINT64_MAX;
            s.speakerReadPos = written - target;
            available = target;
            s.fadeInLeft = kFadeFrames;                    // start softly: no click when sound resumes
        }
        if (s.speakerPlaying && (available > target * 4 || available > FrameRing::kCapacity / 2)) {
            s.speakerReadPos = written - target;  // too far behind: drop latency
            available = target;
        }
        if (s.speakerPlaying && available >= frameCount) {
            s.speakerRing.Read(s.speakerReadPos, out, frameCount);
            s.speakerReadPos += frameCount;
        } else if (s.speakerPlaying) {
            // The Mac stopped sending (or a packet is late): play what is left, then let the last sample die
            // away over ~3 ms instead of cutting the waveform off (a hard cut clicks).
            const uint32_t have = uint32_t(std::min<uint64_t>(available, frameCount));
            if (have) s.speakerRing.Read(s.speakerReadPos, out, have);
            s.speakerReadPos += have;
            int16_t last[kChannels] = {};
            if (have) for (uint32_t c = 0; c < kChannels; ++c) last[c] = out[(have - 1) * kChannels + c];
            for (uint32_t f = have; f < frameCount; ++f) {
                const float g = f - have < kFadeFrames ? 1.0f - float(f - have + 1) / kFadeFrames : 0.0f;
                for (uint32_t c = 0; c < kChannels; ++c) out[f * kChannels + c] = int16_t(last[c] * g);
            }
            // fade the frames already played too, so the drop to silence is smooth
            const uint32_t tail = std::min<uint32_t>(have, kFadeFrames);
            for (uint32_t k = 0; k < tail; ++k) {
                const float g = float(tail - k) / float(tail + 1);
                for (uint32_t c = 0; c < kChannels; ++c) {
                    auto& v = out[(have - tail + k) * kChannels + c];
                    v = int16_t(v * (0.5f + 0.5f * g));
                }
            }
            s.underruns.fetch_add(1, std::memory_order_relaxed);
            s.speakerPlaying = false;  // refill the jitter buffer
            s.resumeAt = written;      // ...with new audio only
            s.framesSinceUnderrun = 0;
        } else {
            if (s.framesSinceUnderrun != UINT64_MAX) s.framesSinceUnderrun += frameCount;
            std::memset(out, 0, size_t(frameCount) * kBytesPerFrame);
        }
        if (s.stopping.load(std::memory_order_relaxed)) {  // soft stop: ~15 ms down to silence, then silence
            constexpr uint32_t kOut = 720;
            for (uint32_t f = 0; f < frameCount; ++f, ++s.fadeOutDone) {
                const float g = s.fadeOutDone < kOut ? 1.0f - float(s.fadeOutDone + 1) / kOut : 0.0f;
                for (uint32_t c = 0; c < kChannels; ++c) out[f * kChannels + c] = int16_t(out[f * kChannels + c] * g);
            }
        }
        if (s.fadeInLeft) {                                // soft start after a gap
            for (uint32_t f = 0; f < frameCount && s.fadeInLeft; ++f, --s.fadeInLeft) {
                const float g = 1.0f - float(s.fadeInLeft) / kFadeFrames;
                for (uint32_t c = 0; c < kChannels; ++c) out[f * kChannels + c] = int16_t(out[f * kChannels + c] * g);
            }
        }
    }
    if (input) {
        // Microphones: cut into 5 ms packets.
        const auto* in = static_cast<const int16_t*>(input);
        ma_uint32 consumed = 0;
        while (consumed < frameCount) {
            const uint32_t n = std::min<uint32_t>(frameCount - consumed, kFramesPerPacket - s.micFill);
            std::memcpy(s.micBuffer + s.micFill * kChannels, in + consumed * kChannels, size_t(n) * kBytesPerFrame);
            s.micFill += n;
            consumed += n;
            if (s.micFill == kFramesPerPacket) {
                if (s.micDelayPackets == 0) {
                    SendMicPacket(s);
                } else {
                    // newest packet into the delay line; the one that has waited long enough goes out
                    const size_t per = size_t(kFramesPerPacket) * kChannels;
                    const uint32_t slot = (s.micRingHead + s.micRingCount) % s.micRingCap;
                    std::memcpy(s.micRing.data() + slot * per, s.micBuffer, per * sizeof(int16_t));
                    ++s.micRingCount;
                    if (s.micRingCount > s.micDelayPackets) {
                        std::memcpy(s.micBuffer, s.micRing.data() + s.micRingHead * per, per * sizeof(int16_t));
                        SendMicPacket(s);
                        s.micRingHead = (s.micRingHead + 1) % s.micRingCap;
                        --s.micRingCount;
                    }
                }
                s.micFill = 0;
            }
        }
    }
}

// (The microphones have one more rule, whatever the password says: only to a Mac on a direct cable, see micOkAddr.)
// Only the Mac that proved the Revive Display password (or, with "only paired computers" on, its key) may send sound to the speakers or receive the microphones
// (revive-auth: /run/reviveos/authorized, written by revive-disk-allow). Without a password every Mac may, as before.
// Re-read at most once a second. Security audit 2026-12-15.
static bool fileSaysOff(const char* path)
{
    char word[8] = {};
    if (FILE* f = fopen(path, "r")) { if (fgets(word, sizeof(word), f)) {} fclose(f); }
    return strncmp(word, "off", 3) == 0;
}

bool SenderAllowed(const sockaddr_in& from)
{
    static std::chrono::steady_clock::time_point last{};
    static bool havePassword = false;
    static std::vector<std::string> allowed;
    const auto now = std::chrono::steady_clock::now();
    if (now - last > std::chrono::seconds(1)) {
        last = now;
        struct stat st{};
        havePassword = (stat("/etc/reviveos/password", &st) == 0 && st.st_size > 0)
                    || stat("/etc/reviveos/only-paired", &st) == 0       // "only paired computers" (revive-pair)
                    || fileSaysOff("/etc/reviveos/network-visible");     // "Only with a cable" (Who Can Connect)
        allowed.clear();
        if (FILE* f = fopen("/run/reviveos/authorized", "r")) {
            char line[128];
            while (fgets(line, sizeof(line), f)) {
                std::string a(line);
                while (!a.empty() && (a.back() == '\n' || a.back() == '\r' || a.back() == ' ')) a.pop_back();
                if (!a.empty()) allowed.push_back(a);
            }
            fclose(f);
        }
    }
    if (!havePassword) return true;
    char text[INET_ADDRSTRLEN] = {};
    if (!inet_ntop(AF_INET, &from.sin_addr, text, sizeof(text))) return false;
    for (const auto& a : allowed) if (a == text) return true;
    return false;
}

void ReceiveLoop(State& s)
{
    alignas(8) uint8_t buffer[2048];
    while (gRunning.load()) {
        sockaddr_in from{};
        socklen_t fromLen = sizeof(from);
        const ssize_t n = recvfrom(s.sock, buffer, sizeof(buffer), 0, reinterpret_cast<sockaddr*>(&from), &fromLen);
        if (n < ssize_t(sizeof(PacketHeader))) continue;
        const auto* header = reinterpret_cast<const PacketHeader*>(buffer);
        if (!IsValid(*header)) continue;
        if (!SenderAllowed(from)) continue;

        switch (PacketType(header->type)) {
        case PacketType::Hello:
            s.mac.store(PackAddress(from), std::memory_order_release);
            break;
        case PacketType::Speaker: {
            s.mac.store(PackAddress(from), std::memory_order_release);
            {
                static uint64_t lastArrival = 0;
                timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
                const uint64_t now = uint64_t(ts.tv_sec) * 1000000000ull + uint64_t(ts.tv_nsec);
                const uint64_t gap = lastArrival ? now - lastArrival : 0;
                lastArrival = now;
                // pauses (no sound playing) are not jitter: only gaps under 0.5 s count
                if (gap < 500000000ull && gap > s.maxGapNs.load(std::memory_order_relaxed)) s.maxGapNs.store(gap, std::memory_order_relaxed);
            }
            {
                const uint32_t r = header->reserved ? uint32_t(header->reserved) * 100u : kSampleRate;   // 0: older sender
                if (r == 44100 || r == 48000 || r == 88200 || r == 96000) s.wantRate.store(r, std::memory_order_relaxed);
            }
            const size_t payloadFrames = (size_t(n) - sizeof(PacketHeader)) / kBytesPerFrame;
            const uint32_t frames = std::min<uint32_t>(header->frames, uint32_t(payloadFrames));
            // Diagnosis (only while /run/reviveos/sound-dump exists): once per creation of that file, the
            // next 30 s of received sound go to /tmp/revive-rx-<n>.raw (48 kHz stereo s16), with the packet log.
            {
                static FILE* dump = nullptr;
                static uint64_t dumped = 0, lastNs = 0, count = 0;
                static uint32_t lastSeq = 0;
                timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
                const uint64_t nowNs = uint64_t(ts.tv_sec) * 1000000000ull + uint64_t(ts.tv_nsec);
                static bool doneForFlag = false;
                const bool flag = access("/run/reviveos/sound-dump", F_OK) == 0;
                if (!flag) doneForFlag = false;
                if (flag && !dump && !doneForFlag) {
                    if (dump) std::fclose(dump);
                    char name[64]; std::snprintf(name, sizeof name, "/tmp/revive-rx-%llu.raw", (unsigned long long)++count);
                    dump = std::fopen(name, "wb"); dumped = 0;
                    std::printf("sound dump: start %s (seq %u)\n", name, header->sequence);
                }
                if (dump && header->sequence != lastSeq + 1 && dumped) std::printf("sound dump: sequence jump %u -> %u\n", lastSeq, header->sequence);
                lastSeq = header->sequence; lastNs = nowNs;
                if (dump) {
                    std::fwrite(buffer + sizeof(PacketHeader), kBytesPerFrame, frames, dump);
                    dumped += frames;
                    if (dumped >= 30 * kSampleRate) { std::fclose(dump); dump = nullptr; doneForFlag = true; std::printf("sound dump: done\n"); }
                }
            }
            s.speakerRing.Write(reinterpret_cast<const int16_t*>(buffer + sizeof(PacketHeader)), frames);
            s.speakerPackets.fetch_add(1, std::memory_order_relaxed);
            break;
        }
        default:
            break;
        }
    }
}

void BeaconLoop(State& s, const Options& opt)
{
    BeaconPacket beacon{};
    FillHeader(beacon.header, PacketType::Beacon, 0, 0);
    beacon.audioPort = kIMacPort;
    std::snprintf(beacon.name, sizeof(beacon.name), "%s", opt.name.c_str());

    auto send = [&](in_addr_t addr) {
        sockaddr_in to{};
        to.sin_family = AF_INET;
        to.sin_port = htons(kMacPort);
        to.sin_addr.s_addr = addr;
        sendto(s.sock, &beacon, sizeof(beacon), 0, reinterpret_cast<const sockaddr*>(&to), sizeof(to));
    };

    while (gRunning.load()) {
        if (!opt.to.empty()) {
            send(inet_addr(opt.to.c_str()));
        } else {
            // The broadcast address of the BEST link that is up: Thunderbolt, then a network cable, then Wi-Fi.
            // The Mac's sound driver sends to wherever the last beacon came from, so beacons on every link let
            // Wi-Fi win even with a Thunderbolt cable in. (255.255.255.255 alone only leaves by the default
            // route, and a direct cable has none: each port's own broadcast address is used.)
            auto rank = [](const char* n) {
                if (std::strncmp(n, "thunderbolt", 11) == 0) return 0;
                if (n[0] == 'e') return 1;               // enp4s0f0, eth0 …
                if (n[0] == 'w') return 2;               // wlan0
                return 3;
            };
            ifaddrs* list = nullptr;
            int best = 99;
            if (getifaddrs(&list) == 0) {
                for (ifaddrs* i = list; i; i = i->ifa_next) {
                    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_BROADCAST) ||
                        !(i->ifa_flags & IFF_RUNNING) || !i->ifa_broadaddr || (i->ifa_flags & IFF_LOOPBACK))
                        continue;
                    best = std::min(best, rank(i->ifa_name));
                }
                for (ifaddrs* i = list; i; i = i->ifa_next) {
                    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_BROADCAST) ||
                        !(i->ifa_flags & IFF_RUNNING) || !i->ifa_broadaddr || (i->ifa_flags & IFF_LOOPBACK) ||
                        rank(i->ifa_name) != best)
                        continue;
                    send(reinterpret_cast<sockaddr_in*>(i->ifa_broadaddr)->sin_addr.s_addr);
                }
                freeifaddrs(list);
            }
            if (best == 99) send(htonl(INADDR_BROADCAST));
        }
        for (int i = 0; i < 10 && gRunning.load(); ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }
}

bool ParseArgs(int argc, char** argv, Options& opt)
{
    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        auto next = [&](std::string& dst) {
            if (i + 1 >= argc) return false;
            dst = argv[++i];
            return true;
        };
        if (a == "--to") { if (!next(opt.to)) return false; }
        else if (a == "--name") { if (!next(opt.name)) return false; }
        else if (a == "--playback") { if (!next(opt.playback)) return false; }
        else if (a == "--capture") { if (!next(opt.capture)) return false; }
        else if (a == "--mic-delay-ms") {
            std::string v;
            if (!next(v)) return false;
            opt.micDelayMs = uint32_t(std::min(2000, std::max(0, std::atoi(v.c_str()))));
        }
        else if (a == "--wifi-latency-ms") {
            std::string v;
            if (!next(v)) return false;
            opt.wifiLatencyMs = uint32_t(std::max(5, std::atoi(v.c_str())));
        }
        else if (a == "--latency-ms") {
            std::string v;
            if (!next(v)) return false;
            opt.latencyMs = uint32_t(std::max(5, std::atoi(v.c_str())));
        }
        else if (a == "--no-mic") { opt.noMic = true; }
        else if (a == "--duplex") { opt.duplex = true; }
        else if (a == "--list") { opt.list = true; }
        else { return false; }
    }
    return true;
}

void PrintUsage()
{
    std::printf(
        "usage: revive-audiod [--to <mac-ip>] [--name <name>] [--playback <part of name>]\n"
        "                   [--capture <part of name>] [--latency-ms <ms>] [--wifi-latency-ms <ms>] [--mic-delay-ms <ms>] [--list]\n");
}

}  // namespace

int main(int argc, char** argv)
{
    Options opt;
    if (!ParseArgs(argc, argv, opt)) {
        PrintUsage();
        return 2;
    }

    ma_context context;
    // The microphones get their own connection to the sound server (own context, own thread): sharing one with the
    // speakers, a stalling microphone (the Cam Link's USB sound overruns all the time) held up the speakers, which
    // popped about once a second (2026-12-17: 26-35 glitches in 20 s with the mic, 6 without).
    ma_context micContext;
    if (ma_context_init(nullptr, 0, nullptr, &micContext) != MA_SUCCESS) {
        std::fprintf(stderr, "audio: could not start\n");
        return 1;
    }
    if (ma_context_init(nullptr, 0, nullptr, &context) != MA_SUCCESS) {
        std::fprintf(stderr, "audio: could not start\n");
        return 1;
    }
    ma_device_info* playbackInfos = nullptr;
    ma_device_info* captureInfos = nullptr;
    ma_uint32 playbackCount = 0;
    ma_uint32 captureCount = 0;
    ma_context_get_devices(&context, &playbackInfos, &playbackCount, &captureInfos, &captureCount);

    if (opt.list) {
        std::printf("Playback devices:\n");
        for (ma_uint32 i = 0; i < playbackCount; ++i) std::printf("  %s%s\n", playbackInfos[i].name, playbackInfos[i].isDefault ? "  (default)" : "");
        std::printf("Capture devices:\n");
        for (ma_uint32 i = 0; i < captureCount; ++i) std::printf("  %s%s\n", captureInfos[i].name, captureInfos[i].isDefault ? "  (default)" : "");
        ma_context_uninit(&context);
        return 0;
    }

    const ma_device_info* playback = PickDevice(playbackInfos, playbackCount, opt.playback);
    const ma_device_info* capture = PickDevice(captureInfos, captureCount, opt.capture, true);
    if (!playback || !capture) {
        std::fprintf(stderr, "audio: no matching %s device (try --list)\n", !playback ? "playback" : "capture");
        ma_context_uninit(&context);
        return 1;
    }

    static State state;  // large (two rings); keep it off the stack
    state.targetFrames.store(kSampleRate * opt.latencyMs / 1000);   // (follows the rate, main loop)
    state.micDelayPackets = opt.micDelayMs * kSampleRate / 1000 / kFramesPerPacket;
    state.micRingCap = opt.micDelayMs * 96000 / 1000 / kFramesPerPacket + 2;   // room for the highest rate
    state.micRing.assign(size_t(state.micRingCap) * kFramesPerPacket * kChannels, 0);
    if (state.micDelayPackets) std::printf("revive-audiod: microphones %u ms later (to match the camera)\n", opt.micDelayMs);

    state.sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    int yes = 1;
    setsockopt(state.sock, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(state.sock, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    timeval timeout{0, 100 * 1000};
    setsockopt(state.sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    sockaddr_in local{};
    local.sin_family = AF_INET;
    local.sin_port = htons(kIMacPort);
    local.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(state.sock, reinterpret_cast<sockaddr*>(&local), sizeof(local)) < 0) {
        std::perror("bind");
        return 1;
    }

    // two devices, not one duplex device (see AudioCallback), opened at the Mac's rate
    ma_device device{}, micDevice{};
    bool haveSpeakers = false, haveMics = false, duplexOpen = false;
    auto closeDevices = [&]() {
        if (duplexOpen) { ma_device_uninit(&device); duplexOpen = false; haveSpeakers = haveMics = false; return; }
        if (haveMics) { ma_device_uninit(&micDevice); haveMics = false; }
        if (haveSpeakers) { ma_device_uninit(&device); haveSpeakers = false; }
    };
    auto openDevices = [&](uint32_t rate) {
        closeDevices();
        state.rate.store(rate);
        // the jitter buffer starts again with fresh audio at the new rate
        state.speakerPlaying = false;
        state.resumeAt = state.speakerRing.Written();
        state.micDelayPackets = opt.micDelayMs * rate / 1000 / kFramesPerPacket;
        state.micRingHead = state.micRingCount = 0;
        state.micFill = 0;
        ma_device_config pc = ma_device_config_init(ma_device_type_playback);
        pc.playback.pDeviceID = &playback->id;
        pc.playback.format = ma_format_s16;
        pc.playback.channels = kChannels;
        pc.sampleRate = rate;
        // Speakers: 20 ms periods, not 5 ms. This thread is not real-time (the iMac has no RTKit), so a 5 ms deadline
        // was missed now and then and the sound server played a gap (a pop). The jitter buffer is longer than this anyway.
        pc.periodSizeInFrames = kFramesPerPacket * 4;
        pc.dataCallback = AudioCallback;
        pc.pUserData = &state;
        ma_device_config cc = ma_device_config_init(ma_device_type_capture);
        cc.capture.pDeviceID = &capture->id;
        cc.capture.format = ma_format_s16;
        cc.capture.channels = kChannels;
        cc.sampleRate = rate;
        // 20 ms like the speakers: asking for 5 ms pulled the whole sound server down to 2.7 ms blocks (pops)
        cc.periodSizeInFrames = kFramesPerPacket * 4;
        cc.dataCallback = AudioCallback;
        cc.pUserData = &state;
        if (opt.duplex && !opt.noMic) {
            ma_device_config dc = ma_device_config_init(ma_device_type_duplex);
            dc.playback = pc.playback;
            dc.capture = cc.capture;
            dc.sampleRate = rate;
            dc.periodSizeInFrames = pc.periodSizeInFrames;
            dc.dataCallback = AudioCallback;
            dc.pUserData = &state;
            if (ma_device_init(&context, &dc, &device) == MA_SUCCESS) {
                if (ma_device_start(&device) == MA_SUCCESS) { duplexOpen = true; haveSpeakers = haveMics = true; }
                else ma_device_uninit(&device);
            }
        }
        if (!duplexOpen) {
            haveSpeakers = ma_device_init(&context, &pc, &device) == MA_SUCCESS;
            if (haveSpeakers && ma_device_start(&device) != MA_SUCCESS) { ma_device_uninit(&device); haveSpeakers = false; }
            haveMics = !opt.noMic && ma_device_init(&micContext, &cc, &micDevice) == MA_SUCCESS;
            if (haveMics && ma_device_start(&micDevice) != MA_SUCCESS) { ma_device_uninit(&micDevice); haveMics = false; }
        }
        std::printf("audio: %u Hz%s%s\n", rate, haveSpeakers ? "" : ", speakers FAILED", haveMics ? "" : ", microphones FAILED");
        std::fflush(stdout);
        return haveSpeakers;
    };
    if (!openDevices(kSampleRate)) {
        std::fprintf(stderr, "audio: could not open the speakers\n");
        return 1;
    }

    std::signal(SIGINT, OnSignal);
    std::signal(SIGTERM, OnSignal);

    std::printf("revive-audiod: speakers = %s, mics = %s, jitter buffer %u ms, beacons to %s\n",
        playback->name, capture->name, opt.latencyMs, opt.to.empty() ? "broadcast" : opt.to.c_str());

    std::thread receiver([&] { ReceiveLoop(state); });
    std::thread beacon([&] { BeaconLoop(state, opt); });

    for (unsigned tick = 0; gRunning.load(); ++tick) {
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
        // the Mac changed its sample rate: reopen at the new one (a short pause, no conversion)
        if (const uint32_t want = state.wantRate.load(); want != state.rate.load()) {
            std::printf("audio: the Mac now sends %u Hz\n", want);
            if (!openDevices(want)) openDevices(kSampleRate);
            // the buffer for the new rate at once (the loop below fine-tunes it). It used to be 0 until the next 2 s tick:
            // the speakers then ran dry in every block, silence, and each one counted as a dropout (2026-12-23)
            state.targetFrames.store(state.rate.load() * opt.latencyMs / 1000);
        }
        // Every 2 s, or at once when the sound has just dropped out twice or more: then the buffer below grows within a
        // fifth of a second instead of two seconds of stutter (the start of a video, 2026-12-23).
        // The microphones: is the Mac's address (it can change: Wi-Fi first, then the cable) on a direct cable? Asked when
        // the address changes and every 5 s (a pulled cable, a link that came up).
        {
            static uint32_t askedAddr = 0;
            static unsigned askedTick = 0;
            static int saidCable = -1;
            const uint64_t m = state.mac.load();
            const uint32_t a = uint32_t(m >> 16);
            if (m != 0 && (a != askedAddr || tick - askedTick >= 25)) {
                askedAddr = a; askedTick = tick;
                in_addr ia{}; ia.s_addr = a;
                const bool cable = OnDirectCable(ia);
                state.micOkAddr.store(cable ? a : 0);
                if (int(cable) != saidCable) {
                    saidCable = int(cable);
                    std::printf(cable ? "microphones: the Mac is on a direct cable, it gets them\n"
                                      : "microphones: the Mac is not on a direct cable, nothing is sent to it\n");
                    std::fflush(stdout);
                }
            }
        }
        static uint32_t dropsAtLastLook = 0;
        static bool sawMac = false;
        const bool firstSight = !sawMac && state.mac.load() != 0;      // the Mac's first packet: its remembered buffer, now
        if (firstSight) sawMac = true;
        const bool urgent = firstSight || uint32_t(state.dropouts.load()) >= dropsAtLastLook + 2;
        if (tick % 10 && !urgent) continue;
        dropsAtLastLook = uint32_t(state.dropouts.load());
        const uint64_t mac = state.mac.load();
        char addr[INET_ADDRSTRLEN] = "none yet";
        if (mac != 0) {
            const sockaddr_in a = UnpackAddress(mac);
            inet_ntop(AF_INET, &a.sin_addr, addr, sizeof(addr));
            // Cable or Wi-Fi? The interface whose subnet holds the Mac's address (wl* = Wi-Fi).
            const bool wifi = OverWifi(a.sin_addr);
            // plus the user's Sound Delay (lip sync), set by the Mac app through revive-control ("sounddelay <ms>")
            uint32_t extraMs = 0;
            if (FILE* f = std::fopen("/run/reviveos/sound-delay-ms", "r")) {
                unsigned v = 0;
                if (std::fscanf(f, "%u", &v) == 1) extraMs = std::min(v, 300u);   // the ring holds 1 s; above half it drops
                std::fclose(f);
            }
            // Adaptive: just above the longest gap between packets seen lately (+3 ms), at least 5 ms on a
            // cable and 40 ms over Wi-Fi, at most the configured buffer; after an underrun 5 ms more for a while.
            // The longest gap is remembered for 30 s (15 readings), and the buffer is set 6 ms above what is needed, so
            // it is resized rarely: every resize restarts the buffer, which is a dropout you hear as glitching
            // (2026-12-17: the Mac's packets come in bursts every 10.7 ms, the longest gaps 20-57 ms; with a 6 s memory
            // and no headroom the buffer was resized about every 15 s).
            constexpr uint32_t kGapWindow = 15, kHeadroomMs = 6, kShrinkAfterMs = 12;
            static uint32_t floorMs = 0, gapHist[kGapWindow] = {}, h = 0, lastUnder = 0, calm = 0, current = 0;
            const uint32_t base = wifi ? opt.wifiLatencyMs : opt.latencyMs;
            // Never below the configured buffer (45 ms on a cable): smaller ones ran dry, and every resize while sound
            // played restarted the buffer, a pop (2026-12-17, TEST: pops at 30 and 41 ms, clean once it sat at 45).
            // It only grows above that (bad link, Wi-Fi). Smaller for music: the Buffer Size menu, later.
            const uint32_t minMs = wifi ? std::max(40u, opt.wifiLatencyMs) : std::max(25u, opt.latencyMs);
            gapHist[h++ % kGapWindow] = uint32_t(state.maxGapNs.exchange(0) / 1000000ull);
            uint32_t gapMs = 0;
            for (uint32_t g : gapHist) gapMs = std::max(gapMs, g);
            // Real dropouts: more buffer, on a cable too, up to what Wi-Fi gets (120 ms). Until 2026-12-23 a cable was
            // stuck at 45 ms, so a link or an iMac that needed more stuttered for good. It comes down slowly on a cable
            // (1 ms a minute): every step down is a short pause, and usually the dropouts would be back.
            // One dropout alone changes nothing on a cable, only a second one within 30 s (more buffer = later sound).
            static uint32_t sinceDrop = 15;
            const uint32_t most = std::max({minMs, base, opt.wifiLatencyMs});
            // What this Mac needed last time is kept until the iMac restarts (this program starts anew with every
            // connection): the same Mac then plays without the dropouts it took to find out.
            static bool loaded = false;
            static std::string keepPath;
            static uint32_t savedFloor = 0;
            if (!loaded) {
                loaded = true;
                if (const char* d = std::getenv("XDG_RUNTIME_DIR")) keepPath = std::string(d) + "/revive-audio-buffer";
                if (FILE* f = keepPath.empty() ? nullptr : std::fopen(keepPath.c_str(), "r")) {
                    char ip[64] = ""; unsigned v = 0;
                    if (std::fscanf(f, "%63s %u", ip, &v) == 2 && std::strcmp(ip, addr) == 0 && v > minMs) {
                        floorMs = savedFloor = std::min(v, most);
                        lastUnder = uint32_t(state.dropouts.load());      // what dropped out before this doesn't count
                        std::printf("speaker buffer: %u ms, as this Mac needed last time\n", floorMs);
                    }
                    std::fclose(f);
                }
            }
            const uint32_t under = uint32_t(state.dropouts.load());
            if (under != lastUnder) {
                // At least the longest gap seen: a Mac that hands its sound over in big blocks (4096 samples = 85 ms: one
                // burst of packets, then nothing for 85 ms; a user's Mac17,5 on macOS 27, 2026-12-23, 11 dropouts a second
                // at 45 ms) is then right after one step instead of four.
                if (wifi || under - lastUnder > 1 || sinceDrop < 15)
                    // (+25: a whole block of the sound server, 1024 samples = 21 ms, must still be there just before the next
                    // burst comes; with gap + 3 it ran dry once more and needed a second step)
                    floorMs = std::min(most, std::max(std::max(floorMs, current) + (wifi ? 5u : 10u), gapMs + 25));
                calm = sinceDrop = 0; lastUnder = under;
            } else if (++calm >= (wifi ? 5u : 30u) && floorMs > 0) { floorMs = floorMs > minMs ? floorMs - 1 : 0; calm = 0; }
            if (sinceDrop < 15) ++sinceDrop;
            if (floorMs != savedFloor && !keepPath.empty()) {
                if (FILE* f = std::fopen(keepPath.c_str(), "w")) { std::fprintf(f, "%s %u\n", addr, floorMs); std::fclose(f); }
                savedFloor = floorMs;
            }
            uint32_t ms = std::clamp(gapMs + 3, minMs, std::max(minMs, base));
            ms = std::max(ms, std::min(floorMs, most));
            // change only when it matters (each change restarts the buffer: a short pause)
            const uint32_t cap = floorMs > base ? most : std::max(minMs, base);
            const bool up = ms > current, bigDown = current > ms + kShrinkAfterMs;
            if (current == 0 || up || bigDown) current = std::min(ms + kHeadroomMs, cap);
            const uint32_t want = state.rate.load() * (current + extraMs) / 1000;
            if (state.targetFrames.load() != want) {
                state.targetFrames.store(want);
                state.resync.store(true);
                std::printf("speaker buffer %u ms (%s, longest packet gap %u ms) + sound delay %u ms\n", current, wifi ? "Wi-Fi" : "cable", gapMs, extraMs);
            }
        }
        std::printf("mac %s | speaker packets %llu | mic packets %llu | underruns %llu, dropouts %llu\n", addr,
            (unsigned long long)state.speakerPackets.load(), (unsigned long long)state.micPackets.load(),
            (unsigned long long)state.underruns.load(), (unsigned long long)state.dropouts.load());
        std::fflush(stdout);
    }

    state.stopping.store(true);                      // fade out (see AudioCallback), then close
    std::this_thread::sleep_for(std::chrono::milliseconds(120));
    receiver.join();
    beacon.join();
    closeDevices();
    ma_context_uninit(&context);
    ma_context_uninit(&micContext);
    close(state.sock);
    return 0;
}

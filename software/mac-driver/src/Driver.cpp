// Revive Display audio driver (Mac side).
//
// A Core Audio HAL plug-in that adds one device, "iMac (Revive Display)", with
//   - an output stream: whatever the Mac plays goes to the iMac's speakers,
//   - an input stream:  the iMac's microphones arrive as the Mac's input.
// Audio travels over UDP to/from revive-audiod on the iMac (see common/ReviveAudioProtocol.h).
// The iMac is found by its beacon, so nothing has to be configured; the device only exists while one is reachable.
//
// Built on libASPL (MIT). Prototype v0.1: no clock-drift compensation yet (a drift shows up as a
// rare resync click), one iMac per network.

#include "FrameRing.h"
#include "ReviveAudioProtocol.h"

#include <aspl/Driver.hpp>

#include <CoreAudio/AudioServerPlugIn.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <net/if_dl.h>
#include <sys/uio.h>
#include <thread>

namespace {

using namespace revive;
using Clock = std::chrono::steady_clock;

// How far behind the newest received mic audio the Mac reads (jitter buffer), in frames.
constexpr int64_t kInputLatencyFrames = 960;  // 20 ms
// Mic audio older than this counts as "the iMac stopped sending".
constexpr auto kMicTimeout = std::chrono::milliseconds(200);

// iMac speaker volume. libASPL's own control multiplies the samples by the slider value as it is (step 1 of 16
// = -24 dB: far too loud), and its top is the iMac's plain hardware level (a bit quiet next to macOS, which
// boosts the iMac's speakers). This one follows a decibel curve like the Mac's own speakers and adds a little
// gain at the top, with a peak limiter so the extra never clips.
constexpr float kVolumeRangeDb = 45.0f;    // slider 0..1 -> -45..0 dB (step 1 of 16 = about -42 dB)
constexpr float kTopBoostDb = 6.0f;        // added at every level; the limiter keeps peaks below full scale
constexpr float kLimitCeiling = 0.97f;
constexpr float kLimitRelease = 0.9995f;   // per frame at 48 kHz: the gain recovers in about 40 ms

// Realtime thread (the device's one output stream): curve + boost + limiter, applied in place.
class SpeakerLevel {
public:
    void Apply(float slider, Float32* frames, UInt32 frameCount, UInt32 channelCount)
    {
        const float gain = slider <= 0.0f ? 0.0f : std::pow(10.0f, ((slider - 1.0f) * kVolumeRangeDb + kTopBoostDb) / 20.0f);
        for (UInt32 f = 0; f < frameCount; f++) {
            Float32* frame = frames + size_t(f) * channelCount;
            float peak = 0.0f;
            for (UInt32 c = 0; c < channelCount; c++) {
                frame[c] *= gain;
                peak = std::max(peak, std::fabs(frame[c]));
            }
            // instant attack (no sample ever passes the ceiling), slow release; both channels together
            envelope_ = std::max(peak, envelope_ * kLimitRelease);
            const float g = envelope_ > kLimitCeiling ? kLimitCeiling / envelope_ : 1.0f;
            for (UInt32 c = 0; c < channelCount; c++) frame[c] *= g;
        }
    }

private:
    float envelope_ = 0.0f;
};

int64_t NowNs()
{
    return std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now().time_since_epoch()).count();
}

// IPv4 address (network order) + port (host order) packed into one atomic value; 0 = unknown.
uint64_t PackAddress(uint32_t addrNetworkOrder, uint16_t port)
{
    return (uint64_t(addrNetworkOrder) << 16) | port;
}

sockaddr_in UnpackAddress(uint64_t packed)
{
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = uint32_t(packed >> 16);
    a.sin_port = htons(uint16_t(packed & 0xFFFF));
    return a;
}

class ReviveHandler : public aspl::ControlRequestHandler, public aspl::IORequestHandler {
public:
    // Control thread, before the first I/O request: open the socket, start the network thread.
    OSStatus OnStartIO() override
    {
        sock_ = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (sock_ < 0) {
            return kAudioHardwareUnspecifiedError;
        }
        int yes = 1;
        setsockopt(sock_, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        setsockopt(sock_, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof(yes));
        timeval timeout{0, 100 * 1000};  // recvfrom wakes up every 100 ms to check running_
        setsockopt(sock_, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

        sockaddr_in local{};
        local.sin_family = AF_INET;
        local.sin_port = htons(kMacPort);
        local.sin_addr.s_addr = htonl(INADDR_ANY);
        if (bind(sock_, reinterpret_cast<sockaddr*>(&local), sizeof(local)) < 0) {
            close(sock_);
            sock_ = -1;
            return kAudioHardwareUnspecifiedError;
        }

        micRing_.Reset();
        boundIf_ = 0;
        readOffsetValid_ = false;
        lastMicNs_.store(0);
        running_.store(true);
        netThread_ = std::thread([this] { NetworkLoop(); });
        return kAudioHardwareNoError;
    }

    // Control thread, after the last I/O request.
    void OnStopIO() override
    {
        running_.store(false);
        if (netThread_.joinable()) {
            netThread_.join();
        }
        if (sock_ >= 0) {
            close(sock_);
            sock_ = -1;
        }
    }

    // Realtime thread: the Mac's mixed output (16-bit stereo) -> iMac speakers.
    /// The device's sample rate (44100, 48000, 88200, 96000): the iMac plays at exactly this rate. Sent in every
    /// speaker packet (header.reserved = rate / 100; 0 = 48000 for older senders).
    std::atomic<uint32_t> rate{kSampleRate};

    /// The speaker volume control (set once at start, before any I/O).
    std::shared_ptr<aspl::VolumeControl> speakerVolume;

    // Realtime thread: mute (libASPL, attached to the stream), then our volume curve (SpeakerLevel).
    void OnProcessMixedOutput(const std::shared_ptr<aspl::Stream>& stream, Float64, Float64,
        Float32* frames, UInt32 frameCount, UInt32 channelCount) override
    {
        stream->ApplyProcessing(frames, frameCount, channelCount);
        if (speakerVolume) speakerLevel_.Apply(speakerVolume->GetScalarValue(), frames, frameCount, channelCount);
    }

    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>&, Float64, Float64,
        const void* bytes, UInt32 bytesCount) override
    {
        const uint64_t dest = imac_.load(std::memory_order_acquire);
        if (dest == 0 || sock_ < 0) {
            return;  // no iMac found yet
        }
        const sockaddr_in to = UnpackAddress(dest);
        const auto* samples = static_cast<const int16_t*>(bytes);
        uint32_t frames = bytesCount / kBytesPerFrame;

        while (frames > 0) {
            const uint32_t n = std::min(frames, kFramesPerPacket);
            auto* header = reinterpret_cast<PacketHeader*>(txBuffer_);
            FillHeader(*header, PacketType::Speaker, speakerSequence_++, uint16_t(n));
            header->reserved = uint16_t(rate.load(std::memory_order_relaxed) / 100);   // the rate, in 100 Hz
            std::memcpy(txBuffer_ + sizeof(PacketHeader), samples, size_t(n) * kBytesPerFrame);
            sendto(sock_, txBuffer_, sizeof(PacketHeader) + size_t(n) * kBytesPerFrame, MSG_DONTWAIT,
                reinterpret_cast<const sockaddr*>(&to), sizeof(to));
            samples += n * kChannels;
            frames -= n;
        }
    }

    // Realtime thread: iMac mics -> the Mac's input. Every client reading the same timestamp gets
    // the same frames, because the ring is addressed by device time + offset, not consumed.
    void OnReadClientInput(const std::shared_ptr<aspl::Client>&, const std::shared_ptr<aspl::Stream>&,
        Float64, Float64 timestamp, void* bytes, UInt32 bytesCount) override
    {
        auto* out = static_cast<int16_t*>(bytes);
        const uint32_t frames = bytesCount / kBytesPerFrame;

        const int64_t lastMic = lastMicNs_.load(std::memory_order_acquire);
        if (lastMic == 0 || NowNs() - lastMic > std::chrono::nanoseconds(kMicTimeout).count()) {
            std::memset(out, 0, bytesCount);  // the iMac isn't sending
            readOffsetValid_ = false;
            return;
        }

        const int64_t written = int64_t(micRing_.Written());
        const int64_t now = int64_t(timestamp);
        int64_t pos = now + readOffset_;

        const bool tooNew = pos + int64_t(frames) > written;
        const bool tooOld = pos < written - int64_t(FrameRing::kCapacity) + kInputLatencyFrames;
        if (!readOffsetValid_ || tooNew || tooOld) {
            if (written < kInputLatencyFrames + int64_t(frames)) {
                std::memset(out, 0, bytesCount);  // still filling the jitter buffer
                return;
            }
            // (Re)align: read kInputLatencyFrames behind the newest audio.
            readOffset_ = written - kInputLatencyFrames - now;
            readOffsetValid_ = true;
            pos = now + readOffset_;
        }
        micRing_.Read(uint64_t(pos), out, frames);
    }

    // Presence watcher (see CreateDriver): the iMac's address from its beacons, and whether audio is running.
    void SetIMac(uint64_t packed, uint32_t ifIndex)
    {
        imacIf_.store(ifIndex, std::memory_order_release);
        imac_.store(packed, std::memory_order_release);
    }
    bool IsRunning() const { return running_.load(); }

private:
    void NetworkLoop()
    {
        alignas(8) uint8_t buffer[2048];
        Clock::time_point lastHello{};

        while (running_.load()) {
            sockaddr_in from{};
            socklen_t fromLen = sizeof(from);
            const ssize_t n = recvfrom(sock_, buffer, sizeof(buffer), 0,
                reinterpret_cast<sockaddr*>(&from), &fromLen);

            if (n >= ssize_t(sizeof(PacketHeader))) {
                const auto* header = reinterpret_cast<const PacketHeader*>(buffer);
                if (IsValid(*header)) {
                    HandlePacket(*header, buffer, size_t(n), from);
                }
            }

            // Out through the port the iMac's beacon came in on. Its cable address (169.254.x.x) is also reachable
            // "via Wi-Fi" in macOS's routing table (every port has a 169.254 route), and the iMac answered for it
            // there: the sound went over Wi-Fi to the wrong port and was dropped (2026-12-16).
            const uint32_t ifIndex = imacIf_.load(std::memory_order_acquire);
            if (ifIndex != boundIf_) {
                unsigned idx = ifIndex;
                setsockopt(sock_, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx));
                boundIf_ = ifIndex;
            }

            // Tell the iMac where to send mic audio, even when the Mac plays nothing.
            const auto now = Clock::now();
            const uint64_t dest = imac_.load(std::memory_order_acquire);
            if (dest != 0 && now - lastHello > std::chrono::seconds(1)) {
                PacketHeader hello{};
                FillHeader(hello, PacketType::Hello, 0, 0);
                const sockaddr_in to = UnpackAddress(dest);
                sendto(sock_, &hello, sizeof(hello), MSG_DONTWAIT,
                    reinterpret_cast<const sockaddr*>(&to), sizeof(to));
                lastHello = now;
            }
        }
    }

    void HandlePacket(const PacketHeader& header, const uint8_t* buffer, size_t size, const sockaddr_in& from)
    {
        switch (PacketType(header.type)) {
        case PacketType::Beacon:
            break;   // the presence watcher chooses the iMac's address and port (see CreateDriver), not every beacon

        case PacketType::Mic: {
            const size_t payloadFrames = (size - sizeof(PacketHeader)) / kBytesPerFrame;
            const uint32_t frames = std::min<uint32_t>(header.frames, uint32_t(payloadFrames));
            if (frames > 0) {
                micRing_.Write(reinterpret_cast<const int16_t*>(buffer + sizeof(PacketHeader)), frames);
                lastMicNs_.store(NowNs(), std::memory_order_release);
            }
            break;
        }

        default:
            break;
        }
    }

    SpeakerLevel speakerLevel_;
    int sock_ = -1;
    std::atomic<bool> running_{false};
    std::thread netThread_;

    std::atomic<uint64_t> imac_{0};  // packed address of the iMac, 0 = not found yet

    std::atomic<uint32_t> imacIf_{0};   // the port the iMac was found on (0 = any)

    uint32_t boundIf_ = 0;

    // Output (realtime thread only).
    uint8_t txBuffer_[kMaxPacketBytes] = {};
    uint32_t speakerSequence_ = 0;

    // Input.
    FrameRing micRing_;
    std::atomic<int64_t> lastMicNs_{0};
    int64_t readOffset_ = 0;        // realtime thread only
    bool readOffsetValid_ = false;  // realtime thread only
};

// The sound device carries the iMac's own name (from its beacons: "Shop 2", …), changing when the iMac is renamed.
class ReviveDevice : public aspl::Device {
public:
    using aspl::Device::Device;

    /// The rates the iMac can play (Mike, 2026-12-16: the iMac follows the Mac's rate, no conversion).
    static constexpr Float64 kRates[] = {44100, 48000, 88200, 96000};
    std::vector<std::shared_ptr<aspl::Stream>> streams;
    std::shared_ptr<ReviveHandler> handler;

protected:
    OSStatus SetNominalSampleRateImpl(Float64 r) override
    {
        const OSStatus st = aspl::Device::SetNominalSampleRateImpl(r);
        if (st != kAudioHardwareNoError) return st;
        for (auto& stream : streams) {
            auto f = stream->GetPhysicalFormat();
            f.mSampleRate = r;
            stream->SetPhysicalFormatAsync(f);
            stream->SetVirtualFormatAsync(f);
        }
        if (handler) handler->rate.store(uint32_t(r), std::memory_order_relaxed);
        return st;
    }

public:
    std::string GetName() const override
    {
        std::lock_guard<std::mutex> lock(nameMutex_);
        return name_;
    }
    void SetIMacName(const std::string& name)
    {
        if (name.empty()) return;
        {
            std::lock_guard<std::mutex> lock(nameMutex_);
            if (name == name_) return;
            name_ = name;
        }
        NotifyPropertyChanged(kAudioObjectPropertyName);
    }

private:
    mutable std::mutex nameMutex_;
    std::string name_ = "iMac";
};

std::shared_ptr<aspl::Driver> CreateDriver()
{
    auto context = std::make_shared<aspl::Context>();

    aspl::DeviceParameters params;
    params.Name = "iMac";   // replaced by the iMac's own name from its first beacon (ReviveDevice)
    params.Manufacturer = "Revive Display";
    params.DeviceUID = "com.revivedisplay.audio.device";
    params.ModelUID = "com.revivedisplay.audio";
    params.SampleRate = kSampleRate;
    params.ChannelCount = kChannels;
    params.EnableMixing = true;

    auto device = std::make_shared<ReviveDevice>(context, params);
    auto handler = std::make_shared<ReviveHandler>();
    {   // iMac speakers: the volume control is not attached to the stream (libASPL would apply it linearly);
        // ReviveHandler::OnProcessMixedOutput applies it with SpeakerLevel instead. Mute stays libASPL's.
        auto stream = device->AddStreamAsync(aspl::Direction::Output);
        handler->speakerVolume = device->AddVolumeControlAsync(kAudioObjectPropertyScopeOutput);
        stream->AttachMuteControl(device->AddMuteControlAsync(kAudioObjectPropertyScopeOutput));
        device->streams.push_back(stream);
    }
    device->streams.push_back(device->AddStreamWithControlsAsync(aspl::Direction::Input));   // iMac microphones
    device->handler = handler;
    // 44.1, 48, 88.2 and 96 kHz: whatever the Mac (or an app such as Ableton) picks, the iMac plays at that rate
    {
        std::vector<AudioValueRange> rates;
        for (Float64 r : ReviveDevice::kRates) rates.push_back({r, r});
        device->SetAvailableSampleRatesAsync(rates);
        for (auto& stream : device->streams) {
            std::vector<AudioStreamRangedDescription> formats;
            for (Float64 r : ReviveDevice::kRates) {
                auto f = stream->GetPhysicalFormat();
                f.mSampleRate = r;
                formats.push_back({f, {r, r}});
            }
            stream->SetAvailablePhysicalFormatsAsync(formats);
            stream->SetAvailableVirtualFormatsAsync(formats);
        }
    }

    device->SetControlHandler(handler);
    device->SetIOHandler(handler);

    auto plugin = std::make_shared<aspl::Plugin>(context);
    auto driver = std::make_shared<aspl::Driver>(context, plugin);

    // The device only exists while a Revive Display iMac is reachable: it appears with the iMac's first beacon and
    // goes away 4 s after the last one (also while audio runs: sound only with the display), so macOS never keeps a dead iMac
    // as its sound output and switches back to the Mac's own speakers by itself.
    // Volume and mute are remembered (macOS's storage for sound drivers): when the device comes back (iMac
    // reachable again, Mac restarted, output switched back), it continues from the level it had, so the volume
    // keys and slider go up or down from there instead of jumping.
    // The device is added ONCE, here, and never removed: while no iMac is reachable it is hidden, not alive and can't be
    // the default, so it doesn't show anywhere. Adding/removing it at run time (plugin device list changes from our
    // thread, also while sound ran) hung coreaudiod twice on Mike's MacBook (2026-12-14): no sound, no volume keys,
    // no System Settings until coreaudiod was killed. Hiding only changes properties of an existing device.
    auto show = [device](bool on) {
        if (on) {
            device->SetIsAlive(true);
            device->SetCanBeDefaultDevice(true);
            device->SetCanBeDefaultSystemDevice(true);
            device->SetIsHidden(false);
        } else {
            device->SetCanBeDefaultDevice(false);
            device->SetCanBeDefaultSystemDevice(false);
            device->SetIsAlive(false);
            device->SetIsHidden(true);
        }
    };
    show(false);
    plugin->AddDevice(device);

    std::thread([plugin, device, handler, driver, show] {
        using Scope = AudioObjectPropertyScope;
        auto vol = [device](Scope sc) { return device->GetVolumeControlCount(sc) ? device->GetVolumeControlByIndex(sc, 0) : nullptr; };
        auto mute = [device](Scope sc) { return device->GetMuteControlCount(sc) ? device->GetMuteControlByIndex(sc, 0) : nullptr; };
        const std::pair<Scope, const char*> levels[] = {{kAudioObjectPropertyScopeOutput, "speakers"},
                                                        {kAudioObjectPropertyScopeInput, "microphones"}};
        float savedVol[2] = {-1, -1};
        int savedMute[2] = {-1, -1};
        auto restoreLevels = [&] {
            auto st = driver->GetStorage();
            for (int i = 0; i < 2; ++i) {
                auto [sc, key] = levels[i];
                if (auto v = vol(sc)) {
                    auto r = st->ReadFloat(std::string(key) + ".volume");
                    if (r.second) { v->SetScalarValue(Float32(r.first)); savedVol[i] = Float32(r.first); }
                }
                if (auto m = mute(sc)) {
                    auto r = st->ReadBoolean(std::string(key) + ".muted");
                    if (r.second) { m->SetIsMuted(r.first); savedMute[i] = r.first; }
                }
            }
        };
        auto saveLevels = [&] {
            auto st = driver->GetStorage();
            for (int i = 0; i < 2; ++i) {
                auto [sc, key] = levels[i];
                if (auto v = vol(sc); v && v->GetScalarValue() != savedVol[i]) {
                    if (st->WriteFloat(std::string(key) + ".volume", v->GetScalarValue())) savedVol[i] = v->GetScalarValue();
                }
                if (auto m = mute(sc); m && int(m->GetIsMuted()) != savedMute[i]) {
                    if (st->WriteBoolean(std::string(key) + ".muted", m->GetIsMuted())) savedMute[i] = m->GetIsMuted();
                }
            }
        };
        const int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (sock < 0) return;
        int yes = 1;
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof(yes));
        timeval timeout{1, 0};
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        setsockopt(sock, IPPROTO_IP, IP_RECVIF, &yes, sizeof(yes));   // which port each beacon came in on
        sockaddr_in local{};
        local.sin_family = AF_INET;
        local.sin_port = htons(kMacPort);
        local.sin_addr.s_addr = htonl(INADDR_ANY);
        if (bind(sock, reinterpret_cast<sockaddr*>(&local), sizeof(local)) < 0) { close(sock); return; }

        bool present = false;
        Clock::time_point lastBeacon{};
        // Which of the iMac's addresses the sound goes to. Its beacons come over every link (cable and Wi-Fi), and
        // taking the latest one made the sound jump between them: each jump restarted the iMac's buffer (45 <-> 120
        // ms) with a beep (2026-12-16). Now: stay on one address; a cable (self-assigned 169.254.x.x: Ethernet
        // cable or Thunderbolt straight to the iMac) beats Wi-Fi; another address only if this one went quiet.
        in_addr_t chosen = 0;
        int chosenRank = 9;
        Clock::time_point chosenSeen{};
        auto rank = [](in_addr_t a) { return (ntohl(a) >> 16) == 0xA9FE ? 0 : 1; };   // 169.254/16 = cable
        alignas(8) uint8_t buffer[2048];
        for (;;) {
            sockaddr_in from{};
            alignas(8) uint8_t control[256];
            iovec iov{buffer, sizeof(buffer)};
            msghdr msg{};
            msg.msg_name = &from; msg.msg_namelen = sizeof(from);
            msg.msg_iov = &iov; msg.msg_iovlen = 1;
            msg.msg_control = control; msg.msg_controllen = sizeof(control);
            const ssize_t n = recvmsg(sock, &msg, 0);
            uint32_t ifIndex = 0;
            // Only after a packet came in: on a timeout (nothing for 1 s, e.g. while the iMac restarts its sound) the
            // control buffer is left as it was, and an entry of length 0 in it made CMSG_NXTHDR return the same entry
            // forever: this thread spun at 100 % CPU, read nothing more, and the device never came back
            // (2026-12-17, the 14" MacBook: 75 min of CPU, sound fell back to HDMI).
            if (n >= 0)
                for (cmsghdr* c = CMSG_FIRSTHDR(&msg); c && c->cmsg_len >= sizeof(cmsghdr); c = CMSG_NXTHDR(&msg, c))
                    if (c->cmsg_level == IPPROTO_IP && c->cmsg_type == IP_RECVIF)
                        ifIndex = reinterpret_cast<const sockaddr_dl*>(CMSG_DATA(c))->sdl_index;
            if (n >= ssize_t(sizeof(BeaconPacket))) {
                const auto* header = reinterpret_cast<const PacketHeader*>(buffer);
                if (IsValid(*header) && PacketType(header->type) == PacketType::Beacon) {
                    const auto* beacon = reinterpret_cast<const BeaconPacket*>(buffer);
                    const in_addr_t a = from.sin_addr.s_addr;
                    const int r = rank(a);
                    const bool stale = chosen != 0 && Clock::now() - chosenSeen > std::chrono::seconds(3);
                    if (a == chosen) chosenSeen = Clock::now();
                    else if (chosen == 0 || r < chosenRank || stale) {
                        chosen = a; chosenRank = r; chosenSeen = Clock::now();
                        handler->SetIMac(PackAddress(a, beacon->audioPort), ifIndex);
                    }
                    if (a != chosen) continue;   // the same iMac over a worse link (or another iMac): ignored
                    device->SetIMacName(std::string(beacon->name, strnlen(beacon->name, sizeof(beacon->name))));
                    lastBeacon = Clock::now();
                    if (!present) { show(true); present = true; restoreLevels(); }
                }
            }
            if (present) saveLevels();
            // gone 4 s after the last beacon, also while sound plays: the iMac stops its sound when its display
            // disconnects (Mike's rule), and macOS then moves the sound back to the Mac by itself
            // gone 4 s after the last beacon (also while sound plays: sound only with the display): hidden and "not alive",
            // so macOS moves the sound back to the Mac by itself; the device itself stays (see show()).
            if (present && Clock::now() - lastBeacon > std::chrono::seconds(4)) {
                show(false);
                present = false;
            }
        }
    }).detach();

    return driver;
}

}  // namespace

extern "C" void* ReviveAudioEntryPoint(CFAllocatorRef, CFUUIDRef typeUUID)
{
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }
    static std::shared_ptr<aspl::Driver> driver = CreateDriver();
    return driver->GetReference();
}

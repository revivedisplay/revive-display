// Revive Display audio link: shared definitions for the Mac driver and the iMac-side service (revive-audiod).
//
// Transport: UDP, 48 kHz, stereo, 16-bit signed little-endian PCM, 240 frames (5 ms) per packet.
// Both ends are little-endian (x86-64 / arm64), so packets are sent in native byte order.
//
//   iMac (revive-audiod, port 47801)                     Mac (driver, port 47800)
//   ------------------------------                     ------------------------
//   Beacon  (every 1 s, broadcast or --to) ----------> learns the iMac's address
//                                          <---------- Hello   (every 1 s while audio runs)
//                                          <---------- Speaker (Mac output -> iMac speakers)
//   Mic     (iMac mics -> Mac input)       ---------->
#pragma once

#include <cstddef>
#include <cstdint>

namespace revive {

constexpr uint32_t kMagic = 0x464C4F57u;  // marks our packets; the same in every version, never change it
constexpr uint16_t kVersion = 1;

constexpr uint16_t kMacPort = 47800;   // the Mac driver listens here (beacons, mic audio)
constexpr uint16_t kIMacPort = 47801;  // revive-audiod listens here (hello, speaker audio)

constexpr uint32_t kSampleRate = 48000;
constexpr uint32_t kChannels = 2;
constexpr uint32_t kBytesPerFrame = kChannels * sizeof(int16_t);
constexpr uint32_t kFramesPerPacket = 240;  // 5 ms

enum class PacketType : uint8_t {
    Beacon = 1,   // iMac -> Mac: "a Revive Display iMac is here"
    Hello = 2,    // Mac -> iMac: "send mic audio to me"
    Speaker = 3,  // Mac -> iMac: audio for the iMac's speakers
    Mic = 4,      // iMac -> Mac: audio from the iMac's microphones
};

#pragma pack(push, 1)
struct PacketHeader {
    uint32_t magic;
    uint16_t version;
    uint8_t type;      // PacketType
    uint8_t channels;  // kChannels for audio packets
    uint32_t sequence;
    uint16_t frames;   // audio frames that follow the header
    uint16_t reserved;
};

struct BeaconPacket {
    PacketHeader header;
    uint16_t audioPort;  // where revive-audiod listens (kIMacPort)
    char name[32];       // the iMac's name (UTF-8, zero-padded): the Mac's sound device is called that
};
#pragma pack(pop)

constexpr size_t kMaxPacketBytes = sizeof(PacketHeader) + kFramesPerPacket * kBytesPerFrame;

inline void FillHeader(PacketHeader& h, PacketType type, uint32_t sequence, uint16_t frames)
{
    h.magic = kMagic;
    h.version = kVersion;
    h.type = static_cast<uint8_t>(type);
    h.channels = static_cast<uint8_t>(kChannels);
    h.sequence = sequence;
    h.frames = frames;
    h.reserved = 0;
}

inline bool IsValid(const PacketHeader& h)
{
    return h.magic == kMagic && h.version == kVersion;
}

}  // namespace revive

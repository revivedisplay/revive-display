// The iMac's camera picture: read from the iMac over TCP (MJPEG, port 47820), decoded with WIC.
#pragma once
#include "common.h"
#include <memory>
#include <mutex>
#include <thread>

// One per process, shared by every stream that's running. The reader thread runs only while at least one stream
// is started, so the iMac's camera (and its green light) is on only while an app is actually using the camera.
class CameraFeed
{
public:
    static CameraFeed& Instance();

    void AddUser();
    void RemoveUser();

    // The newest picture, 1280 x 720 BGRA top-down, or null when there's none (no iMac, not connected yet,
    // connection lost): the stream sends black then.
    std::shared_ptr<const std::vector<BYTE>> Latest();

private:
    CameraFeed() = default;
    void Run(HANDLE stop);
    void Publish(std::shared_ptr<const std::vector<BYTE>> frame);
    bool Decode(IWICImagingFactory* wic, const BYTE* jpeg, size_t size);

    std::mutex usersLock_;
    int users_ = 0;
    std::thread thread_;
    HANDLE stopEvent_ = nullptr;

    SRWLOCK frameLock_ = SRWLOCK_INIT;
    std::shared_ptr<const std::vector<BYTE>> latest_;
};

// Where the app tells the camera which iMac to read from (the camera runs in a Windows service and can't ask it).
// One line: the iMac's IPv4 address. Missing or empty = no iMac connected.
std::wstring CameraAddressFile();

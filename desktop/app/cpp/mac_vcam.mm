// SPDX-License-Identifier: GPL-3.0-or-later
//
// Sends the webcam's frames to the NectarLink camera extension.
//
// The extension runs as the system's _cmiodalassistants user, so it can't open
// a file this app writes: it has its own App Group container. CoreMediaIO is
// the way in. The extension adds a second ("sink") stream to its device, and a
// client enqueues sample buffers on it (CMIODeviceStartStream plus the buffer
// queue of the stream), which the extension then shows as the camera's picture.

#import <CoreMedia/CoreMedia.h>
#import <CoreMediaIO/CMIOHardware.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <stdint.h>
#include <string.h>

#include <algorithm>
#include <chrono>
#include <mutex>
#include <vector>

// Results of nl_vcam_send.
enum {
    NL_VCAM_OK = 0,
    NL_VCAM_NO_DEVICE = 1,  // the camera extension isn't running
    NL_VCAM_NO_SINK = 2,    // the device has no stream to write to (an older extension)
    NL_VCAM_QUEUE = 3,      // CoreMediaIO refused the stream's buffer queue
    NL_VCAM_START = 4,      // ... or starting the stream
    NL_VCAM_BAD_FRAME = 5,
    NL_VCAM_STALLED = 6,    // the extension stopped taking frames; reconnecting
};

// Keep in step with kSinkLongEdge/kSinkShortEdge and the UUIDs in
// desktop/vcam/macos/NectarLinkCamera/CameraProvider.swift. A landscape picture
// goes out as 1920x1080 and a portrait one as 1080x1920, so the camera can
// show either full-frame.
static const int32_t kSinkLongEdge = 1920;
static const int32_t kSinkShortEdge = 1080;
static const uint32_t kSlate = 0xFF121318; // #121318, the extension's idle slate
static NSString *const kDeviceUID = @"8E6C3B74-5D4A-4B9E-9A12-7C8F1E2D3A40";
static NSString *const kDeviceName = @"NectarLink Webcam";

using Clock = std::chrono::steady_clock;

static std::mutex g_mutex;
static CMIODeviceID g_device = 0;
static CMIOStreamID g_sink = 0;
static CMSimpleQueueRef g_queue = NULL;
// Index 0: landscape, 1: portrait.
static CVPixelBufferPoolRef g_pool[2] = {NULL, NULL};
static CMVideoFormatDescriptionRef g_format[2] = {NULL, NULL};
static bool g_started = false;
static int g_last_error = NL_VCAM_OK;
// The epoch, not min(): now - min() overflows. Uptime is always beyond the retry gap.
static Clock::time_point g_last_attempt{};
static Clock::time_point g_full_since = Clock::time_point::min();

static bool get_ids(CMIOObjectID object, CMIOObjectPropertySelector selector, std::vector<CMIOObjectID> &out) {
    CMIOObjectPropertyAddress address = {selector, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain};
    UInt32 size = 0;
    if (CMIOObjectGetPropertyDataSize(object, &address, 0, NULL, &size) != kCMIOHardwareNoError) {
        return false;
    }
    out.resize(size / sizeof(CMIOObjectID));
    UInt32 used = 0;
    if (size == 0) {
        return true;
    }
    if (CMIOObjectGetPropertyData(object, &address, 0, NULL, size, &used, out.data()) != kCMIOHardwareNoError) {
        return false;
    }
    out.resize(used / sizeof(CMIOObjectID));
    return true;
}

static NSString *get_string(CMIOObjectID object, CMIOObjectPropertySelector selector) {
    CMIOObjectPropertyAddress address = {selector, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain};
    CFStringRef value = NULL;
    UInt32 used = 0;
    if (CMIOObjectGetPropertyData(object, &address, 0, NULL, sizeof(value), &used, &value) != kCMIOHardwareNoError ||
        value == NULL) {
        return nil;
    }
    return CFBridgingRelease(value);
}

static bool find_device(CMIODeviceID *device) {
    std::vector<CMIOObjectID> devices;
    if (!get_ids(kCMIOObjectSystemObject, kCMIOHardwarePropertyDevices, devices)) {
        return false;
    }
    for (CMIOObjectID candidate : devices) {
        NSString *uid = get_string(candidate, kCMIODevicePropertyDeviceUID);
        NSString *name = get_string(candidate, kCMIOObjectPropertyName);
        if ((uid != nil && [uid caseInsensitiveCompare:kDeviceUID] == NSOrderedSame) ||
            (name != nil && [name isEqualToString:kDeviceName])) {
            *device = candidate;
            return true;
        }
    }
    return false;
}

// The stream the extension reads from. CoreMediaIO calls the stream a camera
// captures from (the one apps open) direction 1; the sink is the one with 0.
static bool find_sink(CMIODeviceID device, CMIOStreamID *sink) {
    std::vector<CMIOObjectID> streams;
    if (!get_ids(device, kCMIODevicePropertyStreams, streams)) {
        return false;
    }
    for (CMIOObjectID stream : streams) {
        CMIOObjectPropertyAddress address = {kCMIOStreamPropertyDirection, kCMIOObjectPropertyScopeGlobal,
                                             kCMIOObjectPropertyElementMain};
        UInt32 direction = 0;
        UInt32 used = 0;
        if (CMIOObjectGetPropertyData(stream, &address, 0, NULL, sizeof(direction), &used, &direction) ==
                kCMIOHardwareNoError &&
            direction == 0) {
            *sink = stream;
            return true;
        }
    }
    // The extension lists its camera stream first and the sink second.
    if (streams.size() == 2) {
        *sink = streams[1];
        return true;
    }
    return false;
}

static void teardown_locked() {
    if (g_started) {
        CMIODeviceStopStream(g_device, g_sink);
        g_started = false;
    }
    if (g_queue != NULL) {
        CFRelease(g_queue);
        g_queue = NULL;
    }
    for (int i = 0; i < 2; i++) {
        if (g_pool[i] != NULL) {
            CVPixelBufferPoolRelease(g_pool[i]);
            g_pool[i] = NULL;
        }
        if (g_format[i] != NULL) {
            CFRelease(g_format[i]);
            g_format[i] = NULL;
        }
    }
    g_device = 0;
    g_sink = 0;
    g_full_since = Clock::time_point::min();
}

static void queue_altered(CMIOStreamID, void *, void *) {}

static int connect_locked() {
    if (!find_device(&g_device)) {
        return NL_VCAM_NO_DEVICE;
    }
    if (!find_sink(g_device, &g_sink)) {
        return NL_VCAM_NO_SINK;
    }
    if (CMIOStreamCopyBufferQueue(g_sink, queue_altered, NULL, &g_queue) != kCMIOHardwareNoError || g_queue == NULL) {
        g_queue = NULL;
        return NL_VCAM_QUEUE;
    }
    for (int portrait = 0; portrait < 2; portrait++) {
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey : @(portrait ? kSinkShortEdge : kSinkLongEdge),
            (id)kCVPixelBufferHeightKey : @(portrait ? kSinkLongEdge : kSinkShortEdge),
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &g_pool[portrait]) !=
            kCVReturnSuccess) {
            return NL_VCAM_QUEUE;
        }
    }
    if (CMIODeviceStartStream(g_device, g_sink) != kCMIOHardwareNoError) {
        return NL_VCAM_START;
    }
    g_started = true;
    return NL_VCAM_OK;
}

// Aspect-fits the BGRX frame into dst_w x dst_h, the bars in the idle slate.
static void fit_frame(const uint8_t *src, uint32_t src_w, uint32_t src_h, bool mirror, uint8_t *dst,
                      size_t dst_stride, int dst_w, int dst_h) {
    const double scale = std::min((double)dst_w / src_w, (double)dst_h / src_h);
    const int fit_w = std::max(1, std::min(dst_w, (int)(src_w * scale)));
    const int fit_h = std::max(1, std::min(dst_h, (int)(src_h * scale)));
    const int off_x = (dst_w - fit_w) / 2;
    const int off_y = (dst_h - fit_h) / 2;

    std::vector<uint32_t> xmap(fit_w);
    for (int dx = 0; dx < fit_w; dx++) {
        uint32_t sx = std::min(src_w - 1, (uint32_t)(((uint64_t)dx * src_w) / fit_w));
        xmap[dx] = mirror ? src_w - 1 - sx : sx;
    }

    for (int y = 0; y < dst_h; y++) {
        uint32_t *row = (uint32_t *)(dst + (size_t)y * dst_stride);
        if (y < off_y || y >= off_y + fit_h) {
            for (int x = 0; x < dst_w; x++) {
                row[x] = kSlate;
            }
            continue;
        }
        for (int x = 0; x < off_x; x++) {
            row[x] = kSlate;
        }
        const uint32_t sy = std::min(src_h - 1, (uint32_t)(((uint64_t)(y - off_y) * src_h) / fit_h));
        const uint32_t *src_row = (const uint32_t *)(src + (size_t)sy * src_w * 4);
        for (int dx = 0; dx < fit_w; dx++) {
            row[off_x + dx] = src_row[xmap[dx]] | 0xFF000000u;
        }
        for (int x = off_x + fit_w; x < dst_w; x++) {
            row[x] = kSlate;
        }
    }
}

extern "C" {

// Pushes one BGRX frame (width * height * 4 bytes, tightly packed) to the
// camera extension, connecting to it first when needed. Returns an NL_VCAM_*
// code; a failed connection is retried at most every two seconds.
int nl_vcam_send(const uint8_t *bgrx, uint32_t width, uint32_t height, bool mirror) {
    if (bgrx == NULL || width == 0 || height == 0) {
        return NL_VCAM_BAD_FRAME;
    }
    std::lock_guard<std::mutex> lock(g_mutex);
    const Clock::time_point now = Clock::now();

    if (g_queue == NULL) {
        if (now - g_last_attempt < std::chrono::seconds(2)) {
            return g_last_error;
        }
        g_last_attempt = now;
        g_last_error = connect_locked();
        if (g_last_error != NL_VCAM_OK) {
            teardown_locked();
            return g_last_error;
        }
    }

    const int portrait = height > width ? 1 : 0;
    const int out_w = portrait ? kSinkShortEdge : kSinkLongEdge;
    const int out_h = portrait ? kSinkLongEdge : kSinkShortEdge;
    CVPixelBufferRef pixels = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, g_pool[portrait], &pixels) != kCVReturnSuccess) {
        return NL_VCAM_OK; // out of buffers: drop this frame
    }
    CVPixelBufferLockBaseAddress(pixels, 0);
    fit_frame(bgrx, width, height, mirror, (uint8_t *)CVPixelBufferGetBaseAddress(pixels),
              CVPixelBufferGetBytesPerRow(pixels), out_w, out_h);
    CVPixelBufferUnlockBaseAddress(pixels, 0);

    if (g_format[portrait] == NULL &&
        CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixels, &g_format[portrait]) != noErr) {
        CVPixelBufferRelease(pixels);
        return NL_VCAM_QUEUE;
    }
    CMSampleTimingInfo timing = {CMTimeMake(1, 30), CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    OSStatus made = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixels, g_format[portrait], &timing, &sample);
    CVPixelBufferRelease(pixels);
    if (made != noErr || sample == NULL) {
        return NL_VCAM_QUEUE;
    }

    // The queue owns the sample once it takes it.
    if (CMSimpleQueueEnqueue(g_queue, sample) == noErr) {
        g_full_since = Clock::time_point::min();
        return NL_VCAM_OK;
    }
    CFRelease(sample);
    if (g_full_since == Clock::time_point::min()) {
        g_full_since = now;
    } else if (now - g_full_since > std::chrono::seconds(3)) {
        // Nobody is taking frames: the extension was restarted or replaced.
        teardown_locked();
        g_last_attempt = Clock::time_point{};
        return NL_VCAM_STALLED;
    }
    return NL_VCAM_OK; // full for now: drop this frame
}

// Stops sending: the extension goes back to its idle slate.
void nl_vcam_stop() {
    std::lock_guard<std::mutex> lock(g_mutex);
    teardown_locked();
    g_last_attempt = Clock::time_point{};
}

} // extern "C"

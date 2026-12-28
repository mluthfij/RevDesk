// RevDesk Camera: a CoreMediaIO DAL plug-in that shows the tablet camera as "RevDesk Camera".
//
// macOS loads third-party DAL plug-ins only after
//   system-override legacy-camera-plugins-without-sw-camera-indication=on
// (run once in Recovery), and only into apps that allow other teams' code
// (`com.apple.security.cs.disable-library-validation`: Firefox-based browsers, CapCut; not Discord's
// calls, whose renderer lists the cameras, nor Chrome, Safari, Zoom, Teams or Apple's apps). It needs
// no paid developer account.
//
// The plug-in runs inside those apps. RevDesk.app writes frames into a shared file
// (RevDeskCameraFrames.h); a 30 fps timer copies the newest one into the stream, or a dark
// placeholder while RevDesk sends nothing.

#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreMediaIO/CMIOHardwarePlugIn.h>
#include <CoreMediaIO/CMIOSampleBuffer.h>
#include <CoreVideo/CoreVideo.h>
#include <IOKit/audio/IOAudioTypes.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "RevDeskCameraFrames.h"

#define FPS 30

static os_log_t gLog;
static CMIOObjectID gPlugInID, gDeviceID, gStreamID;
static CMVideoFormatDescriptionRef gFormat;
static CFTypeRef gClock;
static CVPixelBufferPoolRef gPool;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static CMSimpleQueueRef gQueue;
static CMIODeviceStreamQueueAlteredProc gAlteredProc;
static void *gAlteredRefCon;
static dispatch_queue_t gTimerQueue;
static dispatch_source_t gTimer;
static UInt64 gSequence;
static UInt32 gRunning;
static pid_t gDeviceMaster = -1;
static UInt32 gExcludeNonDAL;
static ULONG gRefCount;

// MARK: - Shared frames

static int gFd = -1;
static uint8_t *gMap;

static const RevDeskCameraHeader *openFrames(void) {
    if (gMap) return (const RevDeskCameraHeader *)gMap;
    char path[64];
    snprintf(path, sizeof path, "/tmp/com.revdesk.camera.%u", getuid());
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_uid != getuid() || st.st_size < (off_t)REVDESK_CAMERA_FILE_SIZE) {
        close(fd);
        return NULL;
    }
    void *map = mmap(NULL, REVDESK_CAMERA_FILE_SIZE, PROT_READ, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return NULL;
    }
    gFd = fd;
    gMap = map;
    return (const RevDeskCameraHeader *)gMap;
}

static void closeFrames(void) {
    if (gMap) munmap(gMap, REVDESK_CAMERA_FILE_SIZE);
    if (gFd >= 0) close(gFd);
    gMap = NULL;
    gFd = -1;
}

/// Copies RevDesk's newest frame into `buffer`; false when there is none (or it is stale or torn).
static Boolean copyNewestFrame(CVPixelBufferRef buffer) {
    const RevDeskCameraHeader *h = openFrames();
    if (!h) return false;
    if (h->magic != REVDESK_CAMERA_MAGIC || h->version != REVDESK_CAMERA_VERSION || h->width != REVDESK_CAMERA_WIDTH ||
        h->height != REVDESK_CAMERA_HEIGHT || h->bytesPerRow != REVDESK_CAMERA_BYTES_PER_ROW) {
        closeFrames();  // RevDesk may be recreating the file
        return false;
    }
    uint64_t before = __atomic_load_n(&h->sequence, __ATOMIC_ACQUIRE);
    uint64_t updated = __atomic_load_n(&h->updatedNanos, __ATOMIC_ACQUIRE);
    if (before == 0 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - updated > REVDESK_CAMERA_STALE_NS) return false;
    const uint8_t *slot = gMap + REVDESK_CAMERA_HEADER_SIZE + (before & 1) * REVDESK_CAMERA_SLOT_SIZE;
    uint8_t *dst = CVPixelBufferGetBaseAddress(buffer);
    size_t dstRow = CVPixelBufferGetBytesPerRow(buffer);
    for (uint32_t y = 0; y < REVDESK_CAMERA_HEIGHT; y++) {
        memcpy(dst + y * dstRow, slot + y * REVDESK_CAMERA_BYTES_PER_ROW, REVDESK_CAMERA_BYTES_PER_ROW);
    }
    atomic_thread_fence(memory_order_acquire);
    return __atomic_load_n(&h->sequence, __ATOMIC_ACQUIRE) - before < 2;
}

static void fillPlaceholder(CVPixelBufferRef buffer) {
    uint8_t *dst = CVPixelBufferGetBaseAddress(buffer);
    size_t row = CVPixelBufferGetBytesPerRow(buffer);
    const uint32_t pixel = 0xFF1C1714u;  // BGRA little-endian: a dark blue-grey
    for (uint32_t y = 0; y < REVDESK_CAMERA_HEIGHT; y++) {
        uint32_t *p = (uint32_t *)(dst + y * row);
        for (uint32_t x = 0; x < REVDESK_CAMERA_WIDTH; x++) p[x] = pixel;
    }
}

// MARK: - Frames into the stream

static void tick(void *unused) {
    (void)unused;
    pthread_mutex_lock(&gLock);
    CMSimpleQueueRef queue = gQueue;
    if (queue) CFRetain(queue);
    CMIODeviceStreamQueueAlteredProc proc = gAlteredProc;
    void *refCon = gAlteredRefCon;
    pthread_mutex_unlock(&gLock);
    if (!queue) return;
    if (CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue)) {
        CFRelease(queue);
        return;
    }
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, gPool, &buffer) != kCVReturnSuccess) {
        CFRelease(queue);
        return;
    }
    CVPixelBufferLockBaseAddress(buffer, 0);
    if (!copyNewestFrame(buffer)) fillPlaceholder(buffer);
    CVPixelBufferUnlockBaseAddress(buffer, 0);

    UInt64 hostTime = mach_absolute_time();
    CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
    CMIOStreamClockPostTimingEvent(now, hostTime, true, gClock);
    CMSampleTimingInfo timing = {CMTimeMake(1, FPS), now, kCMTimeInvalid};
    // Described from the buffer itself, so it always matches what the pool made.
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, buffer, &format);
    if (status == noErr) {
        status = CMIOSampleBufferCreateForImageBuffer(kCFAllocatorDefault, buffer, format, &timing, gSequence++,
                                                      kCMIOSampleBufferNoDiscontinuities, &sample);
    }
    if (format) CFRelease(format);
    CVPixelBufferRelease(buffer);
    if (status == noErr && sample) {
        if (CMSimpleQueueEnqueue(queue, sample) == noErr) {
            if (proc) proc(gStreamID, sample, refCon);
        } else {
            CFRelease(sample);
        }
    }
    CFRelease(queue);
}

// MARK: - Properties

static void putString(void *data, const char *s) { *(CFStringRef *)data = CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8); }

static Boolean hasProperty(CMIOObjectID object, CMIOObjectPropertySelector sel) {
    if (object == gPlugInID) return sel == kCMIOObjectPropertyName || sel == kCMIOObjectPropertyManufacturer;
    if (object == gDeviceID) {
        switch (sel) {
        case kCMIOObjectPropertyName: case kCMIOObjectPropertyManufacturer: case kCMIODevicePropertyDeviceUID:
        case kCMIODevicePropertyModelUID: case kCMIODevicePropertyTransportType: case kCMIODevicePropertyDeviceIsAlive:
        case kCMIODevicePropertyDeviceHasChanged: case kCMIODevicePropertyDeviceIsRunning:
        case kCMIODevicePropertyDeviceIsRunningSomewhere: case kCMIODevicePropertyDeviceCanBeDefaultDevice:
        case kCMIODevicePropertyHogMode: case kCMIODevicePropertyLatency: case kCMIODevicePropertyStreams:
        case kCMIODevicePropertyExcludeNonDALAccess: case kCMIODevicePropertyDeviceMaster:
        case kCMIODevicePropertyCanProcessAVCCommand: case kCMIODevicePropertyCanProcessRS422Command:
            return true;
        }
        return false;
    }
    if (object == gStreamID) {
        switch (sel) {
        case kCMIOObjectPropertyName: case kCMIOStreamPropertyDirection: case kCMIOStreamPropertyTerminalType:
        case kCMIOStreamPropertyStartingChannel: case kCMIOStreamPropertyLatency:
        case kCMIOStreamPropertyFormatDescription: case kCMIOStreamPropertyFormatDescriptions:
        case kCMIOStreamPropertyFrameRate: case kCMIOStreamPropertyFrameRates: case kCMIOStreamPropertyMinimumFrameRate:
        case kCMIOStreamPropertyFrameRateRanges: case kCMIOStreamPropertyClock:
            return true;
        }
    }
    return false;
}

/// The one stream is an input stream: the output and play-through scopes have none.
static UInt32 streamCount(const CMIOObjectPropertyAddress *address) {
    return address->mScope == kCMIODevicePropertyScopeOutput || address->mScope == kCMIODevicePropertyScopePlayThrough ? 0 : 1;
}

static UInt32 propertySize(CMIOObjectID object, const CMIOObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kCMIOObjectPropertyName: case kCMIOObjectPropertyManufacturer: case kCMIODevicePropertyDeviceUID:
    case kCMIODevicePropertyModelUID:
        return sizeof(CFStringRef);
    case kCMIODevicePropertyHogMode: case kCMIODevicePropertyDeviceMaster:
        return sizeof(pid_t);
    case kCMIODevicePropertyCanProcessAVCCommand: case kCMIODevicePropertyCanProcessRS422Command:
        return sizeof(Boolean);
    case kCMIODevicePropertyStreams:
        return streamCount(address) * sizeof(CMIOStreamID);
    case kCMIOStreamPropertyFormatDescription:
        return sizeof(CMFormatDescriptionRef);
    case kCMIOStreamPropertyFormatDescriptions:
        return sizeof(CFArrayRef);
    case kCMIOStreamPropertyFrameRate: case kCMIOStreamPropertyFrameRates: case kCMIOStreamPropertyMinimumFrameRate:
        return sizeof(Float64);
    case kCMIOStreamPropertyFrameRateRanges:
        return sizeof(AudioValueRange);
    case kCMIOStreamPropertyClock:
        return sizeof(CFTypeRef);
    }
    (void)object;
    return sizeof(UInt32);
}

static void getProperty(CMIOObjectID object, const CMIOObjectPropertyAddress *address, void *data) {
    switch (address->mSelector) {
    case kCMIOObjectPropertyName: putString(data, object == gStreamID ? "RevDesk Camera Stream" : object == gPlugInID ? "RevDesk Camera Plug-In" : "RevDesk Camera"); return;
    case kCMIOObjectPropertyManufacturer: putString(data, "RevDesk"); return;
    case kCMIODevicePropertyDeviceUID: putString(data, "com.revdesk.camera.dal"); return;
    case kCMIODevicePropertyModelUID: putString(data, "RevDesk Camera Model"); return;
    case kCMIODevicePropertyTransportType: *(UInt32 *)data = kIOAudioDeviceTransportTypeVirtual; return;
    case kCMIODevicePropertyDeviceIsAlive: *(UInt32 *)data = 1; return;
    case kCMIODevicePropertyDeviceHasChanged: *(UInt32 *)data = 0; return;
    case kCMIODevicePropertyDeviceIsRunning: case kCMIODevicePropertyDeviceIsRunningSomewhere: *(UInt32 *)data = gRunning; return;
    case kCMIODevicePropertyDeviceCanBeDefaultDevice: *(UInt32 *)data = 1; return;
    case kCMIODevicePropertyHogMode: *(pid_t *)data = -1; return;
    case kCMIODevicePropertyDeviceMaster: *(pid_t *)data = gDeviceMaster; return;
    case kCMIODevicePropertyLatency: *(UInt32 *)data = 0; return;  // same selector as kCMIOStreamPropertyLatency
    case kCMIODevicePropertyStreams: if (streamCount(address)) *(CMIOStreamID *)data = gStreamID; return;
    case kCMIODevicePropertyExcludeNonDALAccess: *(UInt32 *)data = gExcludeNonDAL; return;
    case kCMIODevicePropertyCanProcessAVCCommand: case kCMIODevicePropertyCanProcessRS422Command: *(Boolean *)data = false; return;
    case kCMIOStreamPropertyDirection: *(UInt32 *)data = 1; return;  // 1: input (a camera), 0: output
    case kCMIOStreamPropertyTerminalType: *(UInt32 *)data = 0; return;
    case kCMIOStreamPropertyStartingChannel: *(UInt32 *)data = 1; return;
    case kCMIOStreamPropertyFormatDescription: *(CMFormatDescriptionRef *)data = (CMFormatDescriptionRef)CFRetain(gFormat); return;
    case kCMIOStreamPropertyFormatDescriptions: {
        const void *formats[] = {gFormat};
        *(CFArrayRef *)data = CFArrayCreate(NULL, formats, 1, &kCFTypeArrayCallBacks);
        return;
    }
    case kCMIOStreamPropertyFrameRate: case kCMIOStreamPropertyFrameRates: case kCMIOStreamPropertyMinimumFrameRate:
        *(Float64 *)data = FPS;
        return;
    case kCMIOStreamPropertyFrameRateRanges: *(AudioValueRange *)data = (AudioValueRange){FPS, FPS}; return;
    case kCMIOStreamPropertyClock: *(CFTypeRef *)data = CFRetain(gClock); return;
    }
}

// MARK: - Plug-in interface

static HRESULT QueryInterface(void *self, REFIID iid, LPVOID *out);
static ULONG AddRef(void *self) { (void)self; return ++gRefCount; }
static ULONG Release(void *self) { (void)self; return gRefCount ? --gRefCount : 0; }

static OSStatus Initialize(CMIOHardwarePlugInRef self) { (void)self; return noErr; }

static OSStatus InitializeWithObjectID(CMIOHardwarePlugInRef self, CMIOObjectID objectID) {
    gPlugInID = objectID;
    gLog = os_log_create("com.revdesk.camera.dal", "plugin");
    CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCVPixelFormatType_32BGRA, REVDESK_CAMERA_WIDTH,
                                   REVDESK_CAMERA_HEIGHT, NULL, &gFormat);
    CMIOStreamClockCreate(kCFAllocatorDefault, CFSTR("RevDesk Camera Clock"), &gStreamID, CMTimeMake(1, 10), 100, 10,
                          &gClock);
    int width = REVDESK_CAMERA_WIDTH, height = REVDESK_CAMERA_HEIGHT, format = kCVPixelFormatType_32BGRA;
    CFNumberRef w = CFNumberCreate(NULL, kCFNumberIntType, &width), h = CFNumberCreate(NULL, kCFNumberIntType, &height);
    CFNumberRef f = CFNumberCreate(NULL, kCFNumberIntType, &format);
    CFDictionaryRef surface = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *keys[] = {kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferIOSurfacePropertiesKey};
    const void *values[] = {w, h, f, surface};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, attributes, &gPool);
    CFRelease(attributes);
    CFRelease(surface);
    CFRelease(w);
    CFRelease(h);
    CFRelease(f);
    gTimerQueue = dispatch_queue_create("com.revdesk.camera.dal", DISPATCH_QUEUE_SERIAL);

    OSStatus status = CMIOObjectCreate(self, kCMIOObjectSystemObject, kCMIODeviceClassID, &gDeviceID);
    if (status == noErr) status = CMIOObjectCreate(self, gDeviceID, kCMIOStreamClassID, &gStreamID);
    if (status == noErr) status = CMIOObjectsPublishedAndDied(self, kCMIOObjectSystemObject, 1, &gDeviceID, 0, NULL);
    if (status == noErr) status = CMIOObjectsPublishedAndDied(self, gDeviceID, 1, &gStreamID, 0, NULL);
    os_log(gLog, "RevDesk Camera loaded in %{public}s (status %d)", getprogname(), (int)status);
    return status;
}

static OSStatus Teardown(CMIOHardwarePlugInRef self) { (void)self; return noErr; }
static void ObjectShow(CMIOHardwarePlugInRef self, CMIOObjectID objectID) { (void)self; (void)objectID; }

static Boolean ObjectHasProperty(CMIOHardwarePlugInRef self, CMIOObjectID objectID, const CMIOObjectPropertyAddress *address) {
    (void)self;
    return hasProperty(objectID, address->mSelector);
}

static OSStatus ObjectIsPropertySettable(CMIOHardwarePlugInRef self, CMIOObjectID objectID,
                                         const CMIOObjectPropertyAddress *address, Boolean *isSettable) {
    (void)self;
    if (!hasProperty(objectID, address->mSelector)) return kCMIOHardwareUnknownPropertyError;
    CMIOObjectPropertySelector sel = address->mSelector;
    *isSettable = sel == kCMIOStreamPropertyFormatDescription || sel == kCMIOStreamPropertyFrameRate ||
                  sel == kCMIODevicePropertyDeviceMaster || sel == kCMIODevicePropertyExcludeNonDALAccess;
    return noErr;
}

static OSStatus ObjectGetPropertyDataSize(CMIOHardwarePlugInRef self, CMIOObjectID objectID,
                                          const CMIOObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                          const void *qualifierData, UInt32 *dataSize) {
    (void)self; (void)qualifierDataSize; (void)qualifierData;
    if (!hasProperty(objectID, address->mSelector)) return kCMIOHardwareUnknownPropertyError;
    *dataSize = propertySize(objectID, address);
    return noErr;
}

static OSStatus ObjectGetPropertyData(CMIOHardwarePlugInRef self, CMIOObjectID objectID,
                                      const CMIOObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                      const void *qualifierData, UInt32 dataSize, UInt32 *dataUsed, void *data) {
    (void)self; (void)qualifierDataSize; (void)qualifierData;
    if (!hasProperty(objectID, address->mSelector)) return kCMIOHardwareUnknownPropertyError;
    UInt32 size = propertySize(objectID, address);
    if (dataSize < size) return kCMIOHardwareBadPropertySizeError;
    if (size > 0) getProperty(objectID, address, data);
    *dataUsed = size;
    return noErr;
}

static OSStatus ObjectSetPropertyData(CMIOHardwarePlugInRef self, CMIOObjectID objectID,
                                      const CMIOObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                      const void *qualifierData, UInt32 dataSize, const void *data) {
    (void)self; (void)objectID; (void)qualifierDataSize; (void)qualifierData;
    switch (address->mSelector) {
    case kCMIODevicePropertyDeviceMaster:
        if (dataSize >= sizeof(pid_t)) gDeviceMaster = *(const pid_t *)data;
        return noErr;
    case kCMIODevicePropertyExcludeNonDALAccess:
        if (dataSize >= sizeof(UInt32)) gExcludeNonDAL = *(const UInt32 *)data;
        return noErr;
    case kCMIOStreamPropertyFormatDescription: case kCMIOStreamPropertyFrameRate:
        return noErr;  // one format, one rate
    }
    return kCMIOHardwareUnknownPropertyError;
}

static OSStatus DeviceSuspend(CMIOHardwarePlugInRef self, CMIODeviceID device) { (void)self; (void)device; return noErr; }
static OSStatus DeviceResume(CMIOHardwarePlugInRef self, CMIODeviceID device) { (void)self; (void)device; return noErr; }

static OSStatus DeviceStartStream(CMIOHardwarePlugInRef self, CMIODeviceID device, CMIOStreamID stream) {
    (void)self; (void)device; (void)stream;
    dispatch_sync(gTimerQueue, ^{
        if (gTimer) return;
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gTimerQueue);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC / FPS, NSEC_PER_MSEC);
        dispatch_source_set_event_handler_f(gTimer, tick);
        dispatch_resume(gTimer);
    });
    gRunning = 1;
    os_log(gLog, "RevDesk Camera started in %{public}s", getprogname());
    return noErr;
}

static OSStatus DeviceStopStream(CMIOHardwarePlugInRef self, CMIODeviceID device, CMIOStreamID stream) {
    (void)self; (void)device; (void)stream;
    dispatch_sync(gTimerQueue, ^{
        if (gTimer) dispatch_source_cancel(gTimer);
        gTimer = NULL;
        closeFrames();
    });
    gRunning = 0;
    os_log(gLog, "RevDesk Camera stopped in %{public}s", getprogname());
    return noErr;
}

static OSStatus DeviceProcessAVCCommand(CMIOHardwarePlugInRef self, CMIODeviceID device, CMIODeviceAVCCommand *command) {
    (void)self; (void)device; (void)command;
    return kCMIOHardwareUnspecifiedError;
}

static OSStatus DeviceProcessRS422Command(CMIOHardwarePlugInRef self, CMIODeviceID device, CMIODeviceRS422Command *command) {
    (void)self; (void)device; (void)command;
    return kCMIOHardwareUnspecifiedError;
}

static OSStatus StreamCopyBufferQueue(CMIOHardwarePlugInRef self, CMIOStreamID stream,
                                      CMIODeviceStreamQueueAlteredProc proc, void *refCon, CMSimpleQueueRef *queue) {
    (void)self; (void)stream;
    pthread_mutex_lock(&gLock);
    if (!gQueue) CMSimpleQueueCreate(kCFAllocatorDefault, 30, &gQueue);
    gAlteredProc = proc;
    gAlteredRefCon = refCon;
    *queue = gQueue ? (CMSimpleQueueRef)CFRetain(gQueue) : NULL;
    pthread_mutex_unlock(&gLock);
    return *queue ? noErr : kCMIOHardwareUnspecifiedError;
}

static OSStatus StreamDeckPlay(CMIOHardwarePlugInRef self, CMIOStreamID stream) { (void)self; (void)stream; return kCMIOHardwareUnspecifiedError; }
static OSStatus StreamDeckStop(CMIOHardwarePlugInRef self, CMIOStreamID stream) { (void)self; (void)stream; return kCMIOHardwareUnspecifiedError; }
static OSStatus StreamDeckJog(CMIOHardwarePlugInRef self, CMIOStreamID stream, SInt32 speed) { (void)self; (void)stream; (void)speed; return kCMIOHardwareUnspecifiedError; }
static OSStatus StreamDeckCueTo(CMIOHardwarePlugInRef self, CMIOStreamID stream, Float64 frame, Boolean play) { (void)self; (void)stream; (void)frame; (void)play; return kCMIOHardwareUnspecifiedError; }

static CMIOHardwarePlugInInterface gInterface = {
    NULL, QueryInterface, AddRef, Release,
    Initialize, InitializeWithObjectID, Teardown, ObjectShow, ObjectHasProperty, ObjectIsPropertySettable,
    ObjectGetPropertyDataSize, ObjectGetPropertyData, ObjectSetPropertyData, DeviceSuspend, DeviceResume,
    DeviceStartStream, DeviceStopStream, DeviceProcessAVCCommand, DeviceProcessRS422Command, StreamCopyBufferQueue,
    StreamDeckPlay, StreamDeckStop, StreamDeckJog, StreamDeckCueTo,
};
static CMIOHardwarePlugInInterface *gInterfacePtr = &gInterface;

static HRESULT QueryInterface(void *self, REFIID iid, LPVOID *out) {
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, iid);
    Boolean ok = CFEqual(requested, kCMIOHardwarePlugInInterfaceID) || CFEqual(requested, IUnknownUUID);
    CFRelease(requested);
    if (!ok) {
        *out = NULL;
        return E_NOINTERFACE;
    }
    AddRef(self);
    *out = self;
    return S_OK;
}

__attribute__((visibility("default"))) void *RevDeskCameraDALFactory(CFAllocatorRef allocator, CFUUIDRef typeID) {
    (void)allocator;
    if (!CFEqual(typeID, kCMIOHardwarePlugInTypeID)) return NULL;
    AddRef(&gInterfacePtr);
    return &gInterfacePtr;
}

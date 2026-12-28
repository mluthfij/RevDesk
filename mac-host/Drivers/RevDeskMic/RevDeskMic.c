// RevDesk Mic: a CoreAudio AudioServerPlugIn that gives macOS a microphone fed by the tablet.
//
// It publishes two devices that share one ring buffer:
//   * "RevDesk Mic"       — input only, visible. Zoom, Meet, Discord, QuickTime… record from it.
//   * "RevDesk Mic Feed"  — output only, hidden (kAudioDevicePropertyIsHidden). RevDesk.app finds it
//                          by UID and plays the tablet's microphone into it.
// Both devices run on the same clock (one anchor host time), so a sample written to the feed at
// sample time T is read back by the mic at sample time T: output times run ahead of "now" and input
// times run behind it, so the write always lands first. Read samples are cleared, so the mic goes
// silent when nothing feeds it.
//
// Fixed format: 48 kHz, mono, Float32. No controls, no other dependencies.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

// ---- Object ids ----
enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,  // 1
    kObjectID_MicDevice = 2,
    kObjectID_MicStream = 3,
    kObjectID_FeedDevice = 4,
    kObjectID_FeedStream = 5,
};

#define kSampleRate 48000.0
#define kChannels 1
#define kBytesPerFrame (sizeof(Float32) * kChannels)
#define kRingFrames 16384          // ~341 ms; also the zero time stamp period
#define kSafetyOffset 0
#define kLatencyFrames 0

#define kManufacturer CFSTR("RevDesk")
#define kMicName CFSTR("RevDesk Mic")
#define kMicUID CFSTR("RevDeskMic_UID")
#define kFeedName CFSTR("RevDesk Mic Feed")
#define kFeedUID CFSTR("RevDeskMicFeed_UID")
#define kModelUID CFSTR("RevDeskMic_Model")
#define kBundleID CFSTR("com.revdesk.mic")

// ---- State ----
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount = 0;
static AudioServerPlugInHostRef gHost = NULL;
static Float64 gHostTicksPerFrame = 0;
static UInt64 gAnchorHostTime = 0;
static UInt32 gMicIOCount = 0;
static UInt32 gFeedIOCount = 0;
static Float32 gRing[kRingFrames * kChannels];

// ---- Helpers ----
static Boolean IsDevice(AudioObjectID id) { return id == kObjectID_MicDevice || id == kObjectID_FeedDevice; }
static Boolean IsStream(AudioObjectID id) { return id == kObjectID_MicStream || id == kObjectID_FeedStream; }
static Boolean IsMic(AudioObjectID id) { return id == kObjectID_MicDevice || id == kObjectID_MicStream; }
static AudioObjectID StreamOf(AudioObjectID device) {
    return device == kObjectID_MicDevice ? kObjectID_MicStream : kObjectID_FeedStream;
}
static AudioObjectID DeviceOf(AudioObjectID stream) {
    return stream == kObjectID_MicStream ? kObjectID_MicDevice : kObjectID_FeedDevice;
}

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = kBytesPerFrame;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = kBytesPerFrame;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    return f;
}

#define REQUIRE_SIZE(needed)                                       \
    do {                                                           \
        if (inDataSize < (needed)) return kAudioHardwareBadPropertySizeError; \
    } while (0)

// ---- Forward declarations of the interface ----
static HRESULT TM_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG TM_AddRef(void *inDriver);
static ULONG TM_Release(void *inDriver);
static OSStatus TM_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus TM_CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *);
static OSStatus TM_DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID);
static OSStatus TM_AddDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus TM_RemoveDeviceClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *);
static OSStatus TM_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static OSStatus TM_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *);
static Boolean TM_HasProperty(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
static OSStatus TM_IsPropertySettable(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
static OSStatus TM_GetPropertyDataSize(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
static OSStatus TM_GetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
static OSStatus TM_SetPropertyData(AudioServerPlugInDriverRef, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
static OSStatus TM_StartIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus TM_StopIO(AudioServerPlugInDriverRef, AudioObjectID, UInt32);
static OSStatus TM_GetZeroTimeStamp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, Float64 *, UInt64 *, UInt64 *);
static OSStatus TM_WillDoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, Boolean *, Boolean *);
static OSStatus TM_BeginIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);
static OSStatus TM_DoIOOperation(AudioServerPlugInDriverRef, AudioObjectID, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *, void *, void *);
static OSStatus TM_EndIOOperation(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo *);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    TM_QueryInterface,
    TM_AddRef,
    TM_Release,
    TM_Initialize,
    TM_CreateDevice,
    TM_DestroyDevice,
    TM_AddDeviceClient,
    TM_RemoveDeviceClient,
    TM_PerformDeviceConfigurationChange,
    TM_AbortDeviceConfigurationChange,
    TM_HasProperty,
    TM_IsPropertySettable,
    TM_GetPropertyDataSize,
    TM_GetPropertyData,
    TM_SetPropertyData,
    TM_StartIO,
    TM_StopIO,
    TM_GetZeroTimeStamp,
    TM_WillDoIOOperation,
    TM_BeginIOOperation,
    TM_DoIOOperation,
    TM_EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

// ---- Factory (named in Info.plist) ----
void *RevDeskMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);
void *RevDeskMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) return gDriverRef;
    return NULL;
}

// ---- IUnknown ----
static HRESULT TM_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gStateMutex);
        gRefCount++;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG TM_AddRef(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = ++gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG TM_Release(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount > 0) gRefCount--;
    ULONG count = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

// ---- Basic operations ----
static OSStatus TM_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    Float64 ticksPerSecond = 1e9 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = ticksPerSecond / kSampleRate;
    gAnchorHostTime = mach_absolute_time();
    memset(gRing, 0, sizeof(gRing));
    return kAudioHardwareNoError;
}

static OSStatus TM_CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *out) {
    (void)d; (void)desc; (void)c; (void)out;
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus TM_DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) {
    (void)d; (void)id;
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus TM_AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
    (void)c;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return IsDevice(id) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}
static OSStatus TM_RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
    (void)c;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return IsDevice(id) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}
static OSStatus TM_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) {
    (void)a; (void)i;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return IsDevice(id) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}
static OSStatus TM_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) {
    (void)a; (void)i;
    if (d != gDriverRef) return kAudioHardwareBadObjectError;
    return IsDevice(id) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

// ---- Properties ----
static Boolean TM_HasProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)pid;
    if (d != gDriverRef || a == NULL) return false;
    UInt32 size = 0;
    return TM_GetPropertyDataSize(d, id, pid, a, 0, NULL, &size) == kAudioHardwareNoError;
}

static OSStatus TM_IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (d != gDriverRef || a == NULL || out == NULL) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus status = TM_GetPropertyDataSize(d, id, pid, a, 0, NULL, &size);
    if (status != kAudioHardwareNoError) return status;
    // Apps commonly try to set the rate or format they already have: accept that as a no-op.
    *out = (IsDevice(id) && a->mSelector == kAudioDevicePropertyNominalSampleRate) ||
           (IsStream(id) && (a->mSelector == kAudioStreamPropertyVirtualFormat ||
                             a->mSelector == kAudioStreamPropertyPhysicalFormat));
    return kAudioHardwareNoError;
}

static OSStatus TM_GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    (void)pid; (void)qs; (void)q;
    if (d != gDriverRef || a == NULL || out == NULL) return kAudioHardwareIllegalOperationError;
    switch (id) {
    case kObjectID_PlugIn:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *out = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyOwner:
            *out = sizeof(AudioObjectID); return 0;
        case kAudioObjectPropertyManufacturer:
            *out = sizeof(CFStringRef); return 0;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            *out = 2 * sizeof(AudioObjectID); return 0;
        case kAudioPlugInPropertyTranslateUIDToDevice:
            *out = sizeof(AudioObjectID); return 0;
        case kAudioPlugInPropertyResourceBundle:
            *out = sizeof(CFStringRef); return 0;
        }
        return kAudioHardwareUnknownPropertyError;

    case kObjectID_MicDevice:
    case kObjectID_FeedDevice: {
        Boolean mic = IsMic(id);
        Boolean scopeMatches = a->mScope == kAudioObjectPropertyScopeGlobal ||
                               (mic ? a->mScope == kAudioObjectPropertyScopeInput : a->mScope == kAudioObjectPropertyScopeOutput);
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *out = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyOwner:
            *out = sizeof(AudioObjectID); return 0;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            *out = sizeof(CFStringRef); return 0;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            *out = scopeMatches ? sizeof(AudioObjectID) : 0; return 0;
        case kAudioObjectPropertyControlList:
            *out = 0; return 0;
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockIsStable:
            *out = sizeof(UInt32); return 0;
        case kAudioDevicePropertyRelatedDevices:
            *out = sizeof(AudioObjectID); return 0;
        case kAudioDevicePropertyNominalSampleRate:
            *out = sizeof(Float64); return 0;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *out = sizeof(AudioValueRange); return 0;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *out = 2 * sizeof(UInt32); return 0;
        }
        return kAudioHardwareUnknownPropertyError;
    }

    case kObjectID_MicStream:
    case kObjectID_FeedStream:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *out = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyOwner:
            *out = sizeof(AudioObjectID); return 0;
        case kAudioObjectPropertyOwnedObjects:
            *out = 0; return 0;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *out = sizeof(UInt32); return 0;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *out = sizeof(AudioStreamBasicDescription); return 0;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *out = sizeof(AudioStreamRangedDescription); return 0;
        }
        return kAudioHardwareUnknownPropertyError;
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus TM_GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inDataSize, UInt32 *outSize, void *outData) {
    (void)pid;
    if (d != gDriverRef || a == NULL || outSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;
    switch (id) {
    case kObjectID_PlugIn:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            REQUIRE_SIZE(sizeof(AudioClassID));
            *(AudioClassID *)outData = kAudioObjectClassID; *outSize = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyClass:
            REQUIRE_SIZE(sizeof(AudioClassID));
            *(AudioClassID *)outData = kAudioPlugInClassID; *outSize = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyOwner:
            REQUIRE_SIZE(sizeof(AudioObjectID));
            *(AudioObjectID *)outData = kAudioObjectUnknown; *outSize = sizeof(AudioObjectID); return 0;
        case kAudioObjectPropertyManufacturer:
            REQUIRE_SIZE(sizeof(CFStringRef));
            *(CFStringRef *)outData = kManufacturer; CFRetain(kManufacturer); *outSize = sizeof(CFStringRef); return 0;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            AudioObjectID ids[2] = {kObjectID_MicDevice, kObjectID_FeedDevice};
            UInt32 n = inDataSize / sizeof(AudioObjectID);
            if (n > 2) n = 2;
            memcpy(outData, ids, n * sizeof(AudioObjectID));
            *outSize = n * sizeof(AudioObjectID);
            return 0;
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            REQUIRE_SIZE(sizeof(AudioObjectID));
            if (qs != sizeof(CFStringRef) || q == NULL) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)q;
            AudioObjectID result = kAudioObjectUnknown;
            if (uid != NULL && CFStringCompare(uid, kMicUID, 0) == kCFCompareEqualTo) result = kObjectID_MicDevice;
            else if (uid != NULL && CFStringCompare(uid, kFeedUID, 0) == kCFCompareEqualTo) result = kObjectID_FeedDevice;
            *(AudioObjectID *)outData = result;
            *outSize = sizeof(AudioObjectID);
            return 0;
        }
        case kAudioPlugInPropertyResourceBundle:
            REQUIRE_SIZE(sizeof(CFStringRef));
            *(CFStringRef *)outData = CFSTR(""); *outSize = sizeof(CFStringRef); return 0;
        }
        return kAudioHardwareUnknownPropertyError;

    case kObjectID_MicDevice:
    case kObjectID_FeedDevice: {
        Boolean mic = IsMic(id);
        Boolean scopeMatches = a->mScope == kAudioObjectPropertyScopeGlobal ||
                               (mic ? a->mScope == kAudioObjectPropertyScopeInput : a->mScope == kAudioObjectPropertyScopeOutput);
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            REQUIRE_SIZE(sizeof(AudioClassID));
            *(AudioClassID *)outData = kAudioObjectClassID; *outSize = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyClass:
            REQUIRE_SIZE(sizeof(AudioClassID));
            *(AudioClassID *)outData = kAudioDeviceClassID; *outSize = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyOwner:
            REQUIRE_SIZE(sizeof(AudioObjectID));
            *(AudioObjectID *)outData = kObjectID_PlugIn; *outSize = sizeof(AudioObjectID); return 0;
        case kAudioObjectPropertyName: {
            REQUIRE_SIZE(sizeof(CFStringRef));
            CFStringRef s = mic ? kMicName : kFeedName;
            CFRetain(s); *(CFStringRef *)outData = s; *outSize = sizeof(CFStringRef); return 0;
        }
        case kAudioObjectPropertyManufacturer:
            REQUIRE_SIZE(sizeof(CFStringRef));
            CFRetain(kManufacturer); *(CFStringRef *)outData = kManufacturer; *outSize = sizeof(CFStringRef); return 0;
        case kAudioDevicePropertyDeviceUID: {
            REQUIRE_SIZE(sizeof(CFStringRef));
            CFStringRef s = mic ? kMicUID : kFeedUID;
            CFRetain(s); *(CFStringRef *)outData = s; *outSize = sizeof(CFStringRef); return 0;
        }
        case kAudioDevicePropertyModelUID:
            REQUIRE_SIZE(sizeof(CFStringRef));
            CFRetain(kModelUID); *(CFStringRef *)outData = kModelUID; *outSize = sizeof(CFStringRef); return 0;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (scopeMatches && inDataSize >= sizeof(AudioObjectID)) {
                *(AudioObjectID *)outData = StreamOf(id);
                *outSize = sizeof(AudioObjectID);
            } else {
                *outSize = 0;
            }
            return 0;
        case kAudioObjectPropertyControlList:
            *outSize = 0; return 0;
        case kAudioDevicePropertyTransportType:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = kAudioDeviceTransportTypeVirtual; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyRelatedDevices:
            REQUIRE_SIZE(sizeof(AudioObjectID));
            *(AudioObjectID *)outData = id; *outSize = sizeof(AudioObjectID); return 0;
        case kAudioDevicePropertyClockDomain:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = 0; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyDeviceIsAlive:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = 1; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyDeviceIsRunning:
            REQUIRE_SIZE(sizeof(UInt32));
            pthread_mutex_lock(&gStateMutex);
            *(UInt32 *)outData = (mic ? gMicIOCount : gFeedIOCount) > 0 ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            *outSize = sizeof(UInt32);
            return 0;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            // The mic may become the default input; the feed never becomes anything by default.
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = mic ? 1 : 0; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = 0; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyLatency:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = kLatencyFrames; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertySafetyOffset:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = kSafetyOffset; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyIsHidden:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = mic ? 0 : 1; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyZeroTimeStampPeriod:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = kRingFrames; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyClockIsStable:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = 1; *outSize = sizeof(UInt32); return 0;
        case kAudioDevicePropertyNominalSampleRate:
            REQUIRE_SIZE(sizeof(Float64));
            *(Float64 *)outData = kSampleRate; *outSize = sizeof(Float64); return 0;
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (inDataSize < sizeof(AudioValueRange)) { *outSize = 0; return 0; }
            AudioValueRange r = {kSampleRate, kSampleRate};
            *(AudioValueRange *)outData = r; *outSize = sizeof(AudioValueRange); return 0;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            REQUIRE_SIZE(2 * sizeof(UInt32));
            UInt32 *ch = (UInt32 *)outData;
            ch[0] = 1; ch[1] = 1; *outSize = 2 * sizeof(UInt32); return 0;
        }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    case kObjectID_MicStream:
    case kObjectID_FeedStream: {
        Boolean mic = IsMic(id);
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            REQUIRE_SIZE(sizeof(AudioClassID));
            *(AudioClassID *)outData = kAudioObjectClassID; *outSize = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyClass:
            REQUIRE_SIZE(sizeof(AudioClassID));
            *(AudioClassID *)outData = kAudioStreamClassID; *outSize = sizeof(AudioClassID); return 0;
        case kAudioObjectPropertyOwner:
            REQUIRE_SIZE(sizeof(AudioObjectID));
            *(AudioObjectID *)outData = DeviceOf(id); *outSize = sizeof(AudioObjectID); return 0;
        case kAudioObjectPropertyOwnedObjects:
            *outSize = 0; return 0;
        case kAudioStreamPropertyIsActive:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = 1; *outSize = sizeof(UInt32); return 0;
        case kAudioStreamPropertyDirection:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = mic ? 1 : 0; *outSize = sizeof(UInt32); return 0;
        case kAudioStreamPropertyTerminalType:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = mic ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker;
            *outSize = sizeof(UInt32);
            return 0;
        case kAudioStreamPropertyStartingChannel:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = 1; *outSize = sizeof(UInt32); return 0;
        case kAudioStreamPropertyLatency:
            REQUIRE_SIZE(sizeof(UInt32));
            *(UInt32 *)outData = kLatencyFrames; *outSize = sizeof(UInt32); return 0;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            REQUIRE_SIZE(sizeof(AudioStreamBasicDescription));
            *(AudioStreamBasicDescription *)outData = StreamFormat();
            *outSize = sizeof(AudioStreamBasicDescription);
            return 0;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            if (inDataSize < sizeof(AudioStreamRangedDescription)) { *outSize = 0; return 0; }
            AudioStreamRangedDescription r;
            r.mFormat = StreamFormat();
            r.mSampleRateRange.mMinimum = kSampleRate;
            r.mSampleRateRange.mMaximum = kSampleRate;
            *(AudioStreamRangedDescription *)outData = r;
            *outSize = sizeof(AudioStreamRangedDescription);
            return 0;
        }
        }
        return kAudioHardwareUnknownPropertyError;
    }
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus TM_SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *data) {
    (void)pid; (void)qs; (void)q;
    if (d != gDriverRef || a == NULL || data == NULL) return kAudioHardwareIllegalOperationError;
    if (IsDevice(id) && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (size < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return *(const Float64 *)data == kSampleRate ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    if (IsStream(id) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (size < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *f = (const AudioStreamBasicDescription *)data;
        AudioStreamBasicDescription ours = StreamFormat();
        Boolean same = f->mFormatID == ours.mFormatID && f->mChannelsPerFrame == ours.mChannelsPerFrame &&
                       f->mBitsPerChannel == ours.mBitsPerChannel && (f->mSampleRate == 0 || f->mSampleRate == kSampleRate);
        return same ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    return kAudioHardwareUnknownPropertyError;
}

// ---- IO ----
static OSStatus TM_StartIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 clientID) {
    (void)clientID;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (IsMic(id)) {
        // A fresh start must not replay whatever the feed wrote while nobody listened.
        if (gMicIOCount == 0) memset(gRing, 0, sizeof(gRing));
        gMicIOCount++;
    } else {
        gFeedIOCount++;
    }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus TM_StopIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 clientID) {
    (void)clientID;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (IsMic(id)) {
        if (gMicIOCount > 0) gMicIOCount--;
    } else {
        if (gFeedIOCount > 0) gFeedIOCount--;
    }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus TM_GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 clientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)clientID;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    // One clock for both devices, anchored once, so their sample times line up.
    Float64 ticksPerPeriod = gHostTicksPerFrame * (Float64)kRingFrames;
    UInt64 now = mach_absolute_time();
    UInt64 periods = (UInt64)((Float64)(now - gAnchorHostTime) / ticksPerPeriod);
    *outSampleTime = (Float64)(periods * kRingFrames);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus TM_WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 clientID, UInt32 op, Boolean *outWill, Boolean *outInPlace) {
    (void)clientID;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    Boolean will = IsMic(id) ? (op == kAudioServerPlugInIOOperationReadInput)
                             : (op == kAudioServerPlugInIOOperationWriteMix);
    if (outWill) *outWill = will;
    if (outInPlace) *outInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus TM_BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info) {
    (void)c; (void)op; (void)n; (void)info;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus TM_DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, AudioObjectID stream, UInt32 c, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *mainBuffer, void *secondary) {
    (void)c; (void)stream; (void)secondary;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    if (mainBuffer == NULL || info == NULL || frames == 0) return kAudioHardwareNoError;
    if (frames > kRingFrames) frames = kRingFrames;
    Float32 *buffer = (Float32 *)mainBuffer;

    if (op == kAudioServerPlugInIOOperationWriteMix && id == kObjectID_FeedDevice) {
        UInt64 start = (UInt64)info->mOutputTime.mSampleTime % kRingFrames;
        UInt32 first = frames;
        if (start + first > kRingFrames) first = (UInt32)(kRingFrames - start);
        memcpy(&gRing[start * kChannels], buffer, first * kBytesPerFrame);
        if (first < frames) memcpy(&gRing[0], buffer + first * kChannels, (frames - first) * kBytesPerFrame);
    } else if (op == kAudioServerPlugInIOOperationReadInput && id == kObjectID_MicDevice) {
        UInt64 start = (UInt64)info->mInputTime.mSampleTime % kRingFrames;
        UInt32 first = frames;
        if (start + first > kRingFrames) first = (UInt32)(kRingFrames - start);
        memcpy(buffer, &gRing[start * kChannels], first * kBytesPerFrame);
        memset(&gRing[start * kChannels], 0, first * kBytesPerFrame);
        if (first < frames) {
            memcpy(buffer + first * kChannels, &gRing[0], (frames - first) * kBytesPerFrame);
            memset(&gRing[0], 0, (frames - first) * kBytesPerFrame);
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus TM_EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *info) {
    (void)c; (void)op; (void)n; (void)info;
    if (d != gDriverRef || !IsDevice(id)) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

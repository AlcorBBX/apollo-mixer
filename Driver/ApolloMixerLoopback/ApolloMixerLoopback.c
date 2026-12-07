// Apollo Mixer loopback: an AudioServerPlugIn that turns what the app plays into recordable inputs.
//
// Objects:
//   plug-in (1)
//   └ send device (2, hidden), output stream (3): AL_MAX_SLOTS interleaved stereo pairs
//   └ input devices (dynamic ids), one input stream each: the stereo pair of their slot
//
// Every device runs on one clock (the host clock at the shared nominal rate, one anchor), so the sample time
// of the send device's WriteMix and of an input device's ReadInput address the same ring position: what was
// written for sample time T is read back for sample time T. The app runs on the Apollo clock and resamples
// into the send device itself.

#include <CoreAudio/AudioServerPlugIn.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdbool.h>
#include <string.h>

#include "ApolloLoopback.h"

// MARK: - Constants and state

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_SendDevice = 2,
    kObjectID_SendStream = 3,
    kObjectID_FirstDynamic = 16,
};

#define kRingFrames 16384 // power of two; also the zero time stamp period
#define kSendChannels (AL_MAX_SLOTS * 2)
#define kInputChannels 2

static const Float64 kSampleRates[] = { 44100, 48000, 88200, 96000, 176400, 192000 };
#define kSampleRateCount (sizeof(kSampleRates) / sizeof(kSampleRates[0]))

typedef struct {
    bool used;
    AudioObjectID deviceID;
    AudioObjectID streamID;
    int slot;
    CFStringRef uid;
    CFStringRef name;
    UInt32 ioCount;
} InputDevice;

static AudioServerPlugInHostRef gHost = NULL;
/// Set at the end of Initialize: before that the plug-in object isn't valid for PropertiesChanged.
static bool gInitialized = false;
static UInt32 gRefCount = 0;
static pthread_mutex_t gMutex = PTHREAD_MUTEX_INITIALIZER;

static InputDevice gInputs[AL_MAX_SLOTS];
static AudioObjectID gNextObjectID = kObjectID_FirstDynamic;
static CFPropertyListRef gConfig = NULL;

static Float64 gSampleRate = 48000;
static Float64 gPendingSampleRate = 48000;
static Float64 gHostTicksPerFrame = 0;
static UInt64 gAnchorHostTime = 0;
static UInt64 gClockSeed = 1;
static UInt32 gSendIOCount = 0;
static UInt32 gTotalIOCount = 0;

/// Interleaved stereo per slot.
static Float32 gRing[AL_MAX_SLOTS][kRingFrames * 2];

// MARK: - Helpers

static void UpdateHostTicksPerFrame(void) {
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    Float64 ticksPerSecond = 1.0e9 * (Float64)info.denom / (Float64)info.numer;
    gHostTicksPerFrame = ticksPerSecond / gSampleRate;
}

static InputDevice *FindInput(AudioObjectID objectID, bool *isStream) {
    for (int i = 0; i < AL_MAX_SLOTS; i++) {
        if (!gInputs[i].used) continue;
        if (gInputs[i].deviceID == objectID) {
            if (isStream) *isStream = false;
            return &gInputs[i];
        }
        if (gInputs[i].streamID == objectID) {
            if (isStream) *isStream = true;
            return &gInputs[i];
        }
    }
    return NULL;
}

typedef enum { kKindNone, kKindPlugIn, kKindSendDevice, kKindSendStream, kKindInputDevice, kKindInputStream } Kind;

static Kind Classify(AudioObjectID objectID, InputDevice **outInput) {
    if (objectID == kObjectID_PlugIn) return kKindPlugIn;
    if (objectID == kObjectID_SendDevice) return kKindSendDevice;
    if (objectID == kObjectID_SendStream) return kKindSendStream;
    bool isStream = false;
    InputDevice *input = FindInput(objectID, &isStream);
    if (!input) return kKindNone;
    if (outInput) *outInput = input;
    return isStream ? kKindInputStream : kKindInputDevice;
}

static UInt32 DeviceList(AudioObjectID *out, UInt32 max) {
    UInt32 count = 0;
    if (count < max && out) out[count] = kObjectID_SendDevice;
    count++;
    for (int i = 0; i < AL_MAX_SLOTS; i++) {
        if (!gInputs[i].used) continue;
        if (count < max && out) out[count] = gInputs[i].deviceID;
        count++;
    }
    return count;
}

static AudioStreamBasicDescription Format(Float64 rate, UInt32 channels) {
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = rate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = 4 * channels;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 4 * channels;
    format.mChannelsPerFrame = channels;
    format.mBitsPerChannel = 32;
    return format;
}

static bool IsSupportedRate(Float64 rate) {
    for (UInt32 i = 0; i < kSampleRateCount; i++) {
        if (kSampleRates[i] == rate) return true;
    }
    return false;
}

static void Notify(AudioObjectID objectID, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    AudioServerPlugInHostRef host = gHost;
    if (!host || !gInitialized) return;
    // Notifications go out asynchronously: the HAL may hold its own locks while it calls into us.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        AudioObjectPropertyAddress address = { selector, scope, kAudioObjectPropertyElementMain };
        host->PropertiesChanged(host, objectID, 1, &address);
    });
}

/// Host calls are IPC into coreaudiod, which may be waiting for the very call we are in (SetPropertyData,
/// PerformDeviceConfigurationChange): making them synchronously deadlocks the whole audio system.
/// Every host call outside Initialize goes through a queue.
static void Store(CFStringRef key, CFPropertyListRef value) {
    AudioServerPlugInHostRef host = gHost;
    if (!host || !value) return;
    CFRetain(value);
    CFRetain(key);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        host->WriteToStorage(host, key, value);
        CFRelease(value);
        CFRelease(key);
    });
}

static void RequestRateChange(Float64 rate) {
    AudioServerPlugInHostRef host = gHost;
    if (!host) return;
    pthread_mutex_lock(&gMutex);
    gPendingSampleRate = rate;
    // A struct, not an array: blocks capture structs by value.
    struct { AudioObjectID ids[AL_MAX_SLOTS + 1]; } devices;
    UInt32 count = DeviceList(devices.ids, AL_MAX_SLOTS + 1);
    pthread_mutex_unlock(&gMutex);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (UInt32 i = 0; i < count; i++) host->RequestDeviceConfigurationChange(host, devices.ids[i], 0, NULL);
    });
}

// MARK: - Configuration

static CFStringRef DictString(CFDictionaryRef dict, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    return (value && CFGetTypeID(value) == CFStringGetTypeID()) ? (CFStringRef)value : NULL;
}

/// Publishes the devices the config lists. A device whose UID stays keeps its object id, so clients
/// that have it open keep recording through a rename.
static bool ApplyConfig(CFPropertyListRef config) {
    if (!config || CFGetTypeID(config) != CFDictionaryGetTypeID()) return false;
    CFArrayRef list = CFDictionaryGetValue((CFDictionaryRef)config, CFSTR("devices"));
    if (!list || CFGetTypeID(list) != CFArrayGetTypeID()) return false;

    bool listChanged = false;
    AudioObjectID renamed[AL_MAX_SLOTS];
    int renamedCount = 0;

    pthread_mutex_lock(&gMutex);
    bool keep[AL_MAX_SLOTS] = { false };
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex index = 0; index < count; index++) {
        CFDictionaryRef entry = CFArrayGetValueAtIndex(list, index);
        if (!entry || CFGetTypeID(entry) != CFDictionaryGetTypeID()) continue;
        CFStringRef uid = DictString(entry, CFSTR("uid"));
        CFStringRef name = DictString(entry, CFSTR("name"));
        CFNumberRef slotNumber = CFDictionaryGetValue(entry, CFSTR("slot"));
        int slot = -1;
        if (slotNumber && CFGetTypeID(slotNumber) == CFNumberGetTypeID()) CFNumberGetValue(slotNumber, kCFNumberIntType, &slot);
        if (!uid || !name || slot < 0 || slot >= AL_MAX_SLOTS) continue;

        int found = -1;
        for (int i = 0; i < AL_MAX_SLOTS; i++) {
            if (gInputs[i].used && CFEqual(gInputs[i].uid, uid)) { found = i; break; }
        }
        if (found >= 0) {
            InputDevice *device = &gInputs[found];
            device->slot = slot;
            if (!CFEqual(device->name, name)) {
                CFRelease(device->name);
                device->name = CFStringCreateCopy(NULL, name);
                renamed[renamedCount++] = device->deviceID;
            }
            keep[found] = true;
            continue;
        }
        int free = -1;
        for (int i = 0; i < AL_MAX_SLOTS; i++) {
            if (!gInputs[i].used && !keep[i]) { free = i; break; }
        }
        if (free < 0) continue;
        InputDevice *device = &gInputs[free];
        device->deviceID = gNextObjectID++;
        device->streamID = gNextObjectID++;
        device->slot = slot;
        device->uid = CFStringCreateCopy(NULL, uid);
        device->name = CFStringCreateCopy(NULL, name);
        device->ioCount = 0;
        device->used = true;
        keep[free] = true;
        listChanged = true;
    }
    for (int i = 0; i < AL_MAX_SLOTS; i++) {
        if (!gInputs[i].used || keep[i]) continue;
        InputDevice *device = &gInputs[i];
        gTotalIOCount -= device->ioCount;
        CFRelease(device->uid);
        CFRelease(device->name);
        memset(device, 0, sizeof(*device));
        listChanged = true;
    }
    if (gConfig) CFRelease(gConfig);
    gConfig = CFPropertyListCreateDeepCopy(NULL, config, kCFPropertyListImmutable);
    pthread_mutex_unlock(&gMutex);

    if (listChanged) {
        Notify(kObjectID_PlugIn, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
        Notify(kObjectID_PlugIn, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal);
    }
    for (int i = 0; i < renamedCount; i++) Notify(renamed[i], kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
    return true;
}

static CFPropertyListRef DefaultConfig(void) {
    const void *keys[] = { CFSTR("slot"), CFSTR("uid"), CFSTR("name") };
    int zero = 0;
    CFNumberRef slot = CFNumberCreate(NULL, kCFNumberIntType, &zero);
    const void *values[] = { slot, CFSTR(AL_STREAM_DEVICE_UID), CFSTR("Apollo Mixer Stream") };
    CFDictionaryRef stream = CFDictionaryCreate(NULL, keys, values, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(slot);
    const void *entries[] = { stream };
    CFArrayRef devices = CFArrayCreate(NULL, entries, 1, &kCFTypeArrayCallBacks);
    CFRelease(stream);
    const void *rootKeys[] = { CFSTR("devices") };
    const void *rootValues[] = { devices };
    CFDictionaryRef root = CFDictionaryCreate(NULL, rootKeys, rootValues, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(devices);
    return root;
}

// MARK: - COM

static HRESULT ALQueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG ALAddRef(void *inDriver);
static ULONG ALRelease(void *inDriver);
static OSStatus ALInitialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus ALCreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus ALDestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus ALAddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus ALRemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus ALPerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus ALAbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static Boolean ALHasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus ALIsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus ALGetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus ALGetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus ALSetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus ALStartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus ALStopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus ALGetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus ALWillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus ALBeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus ALDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus ALEndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    ALQueryInterface, ALAddRef, ALRelease,
    ALInitialize, ALCreateDevice, ALDestroyDevice,
    ALAddDeviceClient, ALRemoveDeviceClient,
    ALPerformDeviceConfigurationChange, ALAbortDeviceConfigurationChange,
    ALHasProperty, ALIsPropertySettable, ALGetPropertyDataSize, ALGetPropertyData, ALSetPropertyData,
    ALStartIO, ALStopIO, ALGetZeroTimeStamp,
    ALWillDoIOOperation, ALBeginIOOperation, ALDoIOOperation, ALEndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

/// Factory named in Info.plist (CFPlugInFactories).
void *ApolloMixerLoopback_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID);
void *ApolloMixerLoopback_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (!CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriverRef;
}

static HRESULT ALQueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef || !outInterface) return kAudioHardwareIllegalOperationError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gMutex);
        gRefCount++;
        pthread_mutex_unlock(&gMutex);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG ALAddRef(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gMutex);
    ULONG count = ++gRefCount;
    pthread_mutex_unlock(&gMutex);
    return count;
}

static ULONG ALRelease(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gMutex);
    if (gRefCount > 0) gRefCount--;
    ULONG count = gRefCount;
    pthread_mutex_unlock(&gMutex);
    return count;
}

// MARK: - Basic operations

static OSStatus ALInitialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;
    UpdateHostTicksPerFrame();
    CFPropertyListRef stored = NULL;
    if (inHost->CopyFromStorage(inHost, CFSTR("config"), &stored) != 0 || !stored || !ApplyConfig(stored)) {
        CFPropertyListRef fallback = DefaultConfig();
        ApplyConfig(fallback);
        CFRelease(fallback);
    }
    if (stored) CFRelease(stored);
    CFPropertyListRef rate = NULL;
    if (inHost->CopyFromStorage(inHost, CFSTR("rate"), &rate) == 0 && rate) {
        Float64 value = 0;
        if (CFGetTypeID(rate) == CFNumberGetTypeID() && CFNumberGetValue(rate, kCFNumberFloat64Type, &value) && IsSupportedRate(value)) {
            gSampleRate = gPendingSampleRate = value;
            UpdateHostTicksPerFrame();
        }
        CFRelease(rate);
    }
    gInitialized = true;
    return 0;
}

static OSStatus ALCreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus ALDestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus ALAddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDeviceObjectID; (void)inClientInfo;
    return inDriver == gDriverRef ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus ALRemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDeviceObjectID; (void)inClientInfo;
    return inDriver == gDriverRef ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus ALPerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gMutex);
    bool changed = gSampleRate != gPendingSampleRate;
    if (changed) {
        // All devices share the clock: the first device to apply the change moves them all.
        gSampleRate = gPendingSampleRate;
        UpdateHostTicksPerFrame();
        gAnchorHostTime = mach_absolute_time();
        gClockSeed++;
    }
    Float64 rate = gSampleRate;
    pthread_mutex_unlock(&gMutex);
    if (changed) {
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberFloat64Type, &rate);
        Store(CFSTR("rate"), number);
        CFRelease(number);
    }
    return 0;
}

static OSStatus ALAbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return inDriver == gDriverRef ? 0 : kAudioHardwareBadObjectError;
}

// MARK: - Properties
//
// One function answers both the size and the data: with outData == NULL it only reports the size.

#define PUT(type, value) do { \
    if (outData) { \
        if (inDataSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
        *(type *)outData = (value); \
    } \
    *outDataSize = sizeof(type); \
    return 0; \
} while (0)

#define PUT_CF(value) do { \
    if (outData) { \
        if (inDataSize < sizeof(CFTypeRef)) return kAudioHardwareBadPropertySizeError; \
        CFTypeRef cfValue = (value); \
        *(CFTypeRef *)outData = cfValue ? CFRetain(cfValue) : NULL; \
    } \
    *outDataSize = sizeof(CFTypeRef); \
    return 0; \
} while (0)

static OSStatus PutIDs(const AudioObjectID *ids, UInt32 count, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (outData) {
        UInt32 fit = inDataSize / sizeof(AudioObjectID);
        if (fit < count) count = fit;
        memcpy(outData, ids, count * sizeof(AudioObjectID));
    }
    *outDataSize = count * sizeof(AudioObjectID);
    return 0;
}

static OSStatus PlugInProperty(const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer: PUT_CF(CFSTR(AL_MANUFACTURER));
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        AudioObjectID ids[AL_MAX_SLOTS + 1];
        pthread_mutex_lock(&gMutex);
        UInt32 count = DeviceList(ids, AL_MAX_SLOTS + 1);
        pthread_mutex_unlock(&gMutex);
        return PutIDs(ids, count, inDataSize, outDataSize, outData);
    }
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        AudioObjectID result = kAudioObjectUnknown;
        if (outData) {
            if (qualifierSize != sizeof(CFStringRef) || !qualifier) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)qualifier;
            if (uid && CFEqual(uid, CFSTR(AL_SEND_DEVICE_UID))) {
                result = kObjectID_SendDevice;
            } else if (uid) {
                pthread_mutex_lock(&gMutex);
                for (int i = 0; i < AL_MAX_SLOTS; i++) {
                    if (gInputs[i].used && CFEqual(gInputs[i].uid, uid)) result = gInputs[i].deviceID;
                }
                pthread_mutex_unlock(&gMutex);
            }
        }
        PUT(AudioObjectID, result);
    }
    case kAudioPlugInPropertyResourceBundle: PUT_CF(CFSTR(""));
    case kAudioObjectPropertyCustomPropertyInfoList: {
        AudioServerPlugInCustomPropertyInfo info = { AL_CONFIG_SELECTOR, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone };
        PUT(AudioServerPlugInCustomPropertyInfo, info);
    }
    case AL_CONFIG_SELECTOR: {
        if (!outData) { *outDataSize = sizeof(CFPropertyListRef); return 0; }
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        pthread_mutex_lock(&gMutex);
        *(CFPropertyListRef *)outData = gConfig ? CFPropertyListCreateDeepCopy(NULL, gConfig, kCFPropertyListImmutable) : NULL;
        pthread_mutex_unlock(&gMutex);
        *outDataSize = sizeof(CFPropertyListRef);
        return 0;
    }
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus DeviceProperty(AudioObjectID objectID, InputDevice *input, const AudioObjectPropertyAddress *address, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    bool isSend = input == NULL;
    AudioObjectPropertyScope ownScope = isSend ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;
    bool scopeMatches = address->mScope == kAudioObjectPropertyScopeGlobal || address->mScope == ownScope;
    UInt32 channels = isSend ? kSendChannels : kInputChannels;
    AudioObjectID streamID = isSend ? kObjectID_SendStream : input->streamID;

    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObjectID_PlugIn);
    case kAudioObjectPropertyName: {
        if (isSend) PUT_CF(CFSTR("Apollo Mixer Send"));
        if (!outData) { *outDataSize = sizeof(CFStringRef); return 0; }
        pthread_mutex_lock(&gMutex);
        CFStringRef name = CFStringCreateCopy(NULL, input->name);
        pthread_mutex_unlock(&gMutex);
        if (inDataSize < sizeof(CFStringRef)) { CFRelease(name); return kAudioHardwareBadPropertySizeError; }
        *(CFStringRef *)outData = name;
        *outDataSize = sizeof(CFStringRef);
        return 0;
    }
    case kAudioObjectPropertyManufacturer: PUT_CF(CFSTR(AL_MANUFACTURER));
    case kAudioObjectPropertyOwnedObjects:
        return PutIDs(&streamID, scopeMatches ? 1 : 0, inDataSize, outDataSize, outData);
    case kAudioDevicePropertyDeviceUID: {
        if (isSend) PUT_CF(CFSTR(AL_SEND_DEVICE_UID));
        if (!outData) { *outDataSize = sizeof(CFStringRef); return 0; }
        pthread_mutex_lock(&gMutex);
        CFStringRef uid = CFStringCreateCopy(NULL, input->uid);
        pthread_mutex_unlock(&gMutex);
        if (inDataSize < sizeof(CFStringRef)) { CFRelease(uid); return kAudioHardwareBadPropertySizeError; }
        *(CFStringRef *)outData = uid;
        *outDataSize = sizeof(CFStringRef);
        return 0;
    }
    case kAudioDevicePropertyModelUID: PUT_CF(CFSTR("ApolloMixerLoopback:model"));
    case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyRelatedDevices: return PutIDs(&objectID, 1, inDataSize, outDataSize, outData);
    case kAudioDevicePropertyClockDomain: PUT(UInt32, 0);
    case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning: {
        pthread_mutex_lock(&gMutex);
        UInt32 running = (isSend ? gSendIOCount : input->ioCount) > 0;
        pthread_mutex_unlock(&gMutex);
        PUT(UInt32, running);
    }
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        PUT(UInt32, (!isSend && address->mScope == kAudioObjectPropertyScopeInput) ? 1 : 0);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);
    case kAudioDevicePropertyLatency: PUT(UInt32, 0);
    case kAudioDevicePropertyStreams:
        return PutIDs(&streamID, scopeMatches ? 1 : 0, inDataSize, outDataSize, outData);
    case kAudioObjectPropertyControlList: return PutIDs(NULL, 0, inDataSize, outDataSize, outData);
    case kAudioDevicePropertySafetyOffset: PUT(UInt32, 0);
    case kAudioDevicePropertyNominalSampleRate: PUT(Float64, gSampleRate);
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        UInt32 count = kSampleRateCount;
        if (outData) {
            UInt32 fit = inDataSize / sizeof(AudioValueRange);
            if (fit < count) count = fit;
            AudioValueRange *ranges = outData;
            for (UInt32 i = 0; i < count; i++) ranges[i] = (AudioValueRange){ kSampleRates[i], kSampleRates[i] };
        }
        *outDataSize = count * sizeof(AudioValueRange);
        return 0;
    }
    case kAudioDevicePropertyIsHidden: PUT(UInt32, isSend ? 1 : 0);
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        UInt32 pair[2] = { 1, 2 };
        if (outData) {
            if (inDataSize < sizeof(pair)) return kAudioHardwareBadPropertySizeError;
            memcpy(outData, pair, sizeof(pair));
        }
        *outDataSize = sizeof(pair);
        return 0;
    }
    case kAudioDevicePropertyPreferredChannelLayout: {
        UInt32 size = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + channels * sizeof(AudioChannelDescription));
        if (outData) {
            if (inDataSize < size) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout *layout = outData;
            memset(layout, 0, size);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = channels;
            for (UInt32 i = 0; i < channels; i++) {
                layout->mChannelDescriptions[i].mChannelLabel = (i % 2 == 0) ? kAudioChannelLabel_Left : kAudioChannelLabel_Right;
            }
        }
        *outDataSize = size;
        return 0;
    }
    case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kRingFrames);
    case kAudioDevicePropertyClockIsStable: PUT(UInt32, 1);
    case kAudioDevicePropertyConfigurationApplication: PUT_CF(CFSTR("com.apple.audio.AudioMIDISetup"));
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus StreamProperty(AudioObjectID ownerID, bool isInput, const AudioObjectPropertyAddress *address, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    UInt32 channels = isInput ? kInputChannels : kSendChannels;
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner: PUT(AudioObjectID, ownerID);
    case kAudioObjectPropertyOwnedObjects: return PutIDs(NULL, 0, inDataSize, outDataSize, outData);
    case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
    case kAudioStreamPropertyDirection: PUT(UInt32, isInput ? 1 : 0);
    case kAudioStreamPropertyTerminalType: PUT(UInt32, isInput ? kAudioStreamTerminalTypeLine : kAudioStreamTerminalTypeLine);
    case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
    case kAudioStreamPropertyLatency: PUT(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, Format(gSampleRate, channels));
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        UInt32 count = kSampleRateCount;
        if (outData) {
            UInt32 fit = inDataSize / sizeof(AudioStreamRangedDescription);
            if (fit < count) count = fit;
            AudioStreamRangedDescription *formats = outData;
            for (UInt32 i = 0; i < count; i++) {
                formats[i].mFormat = Format(kSampleRates[i], channels);
                formats[i].mSampleRateRange = (AudioValueRange){ kSampleRates[i], kSampleRates[i] };
            }
        }
        *outDataSize = count * sizeof(AudioStreamRangedDescription);
        return 0;
    }
    default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Property(AudioObjectID objectID, const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    InputDevice *input = NULL;
    pthread_mutex_lock(&gMutex);
    Kind kind = Classify(objectID, &input);
    AudioObjectID ownerID = input ? input->deviceID : kObjectID_SendDevice;
    pthread_mutex_unlock(&gMutex);
    switch (kind) {
    case kKindPlugIn: return PlugInProperty(address, qualifierSize, qualifier, inDataSize, outDataSize, outData);
    case kKindSendDevice: return DeviceProperty(objectID, NULL, address, inDataSize, outDataSize, outData);
    case kKindInputDevice: return DeviceProperty(objectID, input, address, inDataSize, outDataSize, outData);
    case kKindSendStream: return StreamProperty(kObjectID_SendDevice, false, address, inDataSize, outDataSize, outData);
    case kKindInputStream: return StreamProperty(ownerID, true, address, inDataSize, outDataSize, outData);
    default: return kAudioHardwareBadObjectError;
    }
}

static Boolean ALHasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || !inAddress) return false;
    UInt32 size = 0;
    return Property(inObjectID, inAddress, 0, NULL, 0, &size, NULL) == 0;
}

static bool IsSettable(AudioObjectID objectID, const AudioObjectPropertyAddress *address) {
    pthread_mutex_lock(&gMutex);
    Kind kind = Classify(objectID, NULL);
    pthread_mutex_unlock(&gMutex);
    switch (kind) {
    case kKindPlugIn: return address->mSelector == AL_CONFIG_SELECTOR;
    case kKindSendDevice:
    case kKindInputDevice: return address->mSelector == kAudioDevicePropertyNominalSampleRate;
    case kKindSendStream:
    case kKindInputStream:
        return address->mSelector == kAudioStreamPropertyVirtualFormat || address->mSelector == kAudioStreamPropertyPhysicalFormat
            || address->mSelector == kAudioStreamPropertyIsActive;
    default: return false;
    }
}

static OSStatus ALIsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;
    if (!ALHasProperty(inDriver, inObjectID, 0, inAddress)) return kAudioHardwareUnknownPropertyError;
    *outIsSettable = IsSettable(inObjectID, inAddress);
    return 0;
}

static OSStatus ALGetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;
    return Property(inObjectID, inAddress, inQualifierDataSize, inQualifierData, 0, outDataSize, NULL);
}

static OSStatus ALGetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    return Property(inObjectID, inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
}

static OSStatus ALSetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !inData) return kAudioHardwareIllegalOperationError;
    if (!ALHasProperty(inDriver, inObjectID, 0, inAddress)) return kAudioHardwareUnknownPropertyError;
    if (!IsSettable(inObjectID, inAddress)) return kAudioHardwareUnsupportedOperationError;

    switch (inAddress->mSelector) {
    case AL_CONFIG_SELECTOR: {
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        CFPropertyListRef config = *(const CFPropertyListRef *)inData;
        if (!ApplyConfig(config)) return kAudioHardwareIllegalOperationError;
        Store(CFSTR("config"), config);
        return 0;
    }
    case kAudioDevicePropertyNominalSampleRate: {
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 rate = *(const Float64 *)inData;
        if (!IsSupportedRate(rate)) return kAudioHardwareIllegalOperationError;
        if (rate != gSampleRate) RequestRateChange(rate);
        return 0;
    }
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *format = inData;
        pthread_mutex_lock(&gMutex);
        Kind kind = Classify(inObjectID, NULL);
        pthread_mutex_unlock(&gMutex);
        UInt32 channels = kind == kKindSendStream ? kSendChannels : kInputChannels;
        if (format->mFormatID != kAudioFormatLinearPCM || format->mChannelsPerFrame != channels || format->mBitsPerChannel != 32
            || !(format->mFormatFlags & kAudioFormatFlagIsFloat) || !IsSupportedRate(format->mSampleRate)) {
            return kAudioDeviceUnsupportedFormatError;
        }
        if (format->mSampleRate != gSampleRate) RequestRateChange(format->mSampleRate);
        return 0;
    }
    case kAudioStreamPropertyIsActive: return 0;
    default: return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - IO

static OSStatus ALStartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gMutex);
    InputDevice *input = NULL;
    Kind kind = Classify(inDeviceObjectID, &input);
    if (kind != kKindSendDevice && kind != kKindInputDevice) {
        pthread_mutex_unlock(&gMutex);
        return kAudioHardwareBadDeviceError;
    }
    if (gTotalIOCount == 0) {
        gAnchorHostTime = mach_absolute_time();
        gClockSeed++;
        memset(gRing, 0, sizeof(gRing));
    }
    gTotalIOCount++;
    if (kind == kKindSendDevice) gSendIOCount++; else input->ioCount++;
    pthread_mutex_unlock(&gMutex);
    return 0;
}

static OSStatus ALStopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gMutex);
    InputDevice *input = NULL;
    Kind kind = Classify(inDeviceObjectID, &input);
    if (kind == kKindSendDevice && gSendIOCount > 0) {
        gSendIOCount--;
        if (gTotalIOCount > 0) gTotalIOCount--;
        // Nobody writes any more: the inputs must go silent instead of looping the last ring lap.
        if (gSendIOCount == 0) memset(gRing, 0, sizeof(gRing));
    } else if (kind == kKindInputDevice && input->ioCount > 0) {
        input->ioCount--;
        if (gTotalIOCount > 0) gTotalIOCount--;
    }
    pthread_mutex_unlock(&gMutex);
    return 0;
}

static OSStatus ALGetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inDeviceObjectID; (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    // Stateless and shared: every device derives the same time line from the one anchor.
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gHostTicksPerFrame * kRingFrames;
    UInt64 anchor = gAnchorHostTime;
    UInt64 periods = now > anchor ? (UInt64)((Float64)(now - anchor) / ticksPerPeriod) : 0;
    *outSampleTime = (Float64)(periods * kRingFrames);
    *outHostTime = anchor + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = gClockSeed;
    return 0;
}

static OSStatus ALWillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    bool isSend = inDeviceObjectID == kObjectID_SendDevice;
    *outWillDo = isSend ? inOperationID == kAudioServerPlugInIOOperationWriteMix : inOperationID == kAudioServerPlugInIOOperationReadInput;
    *outWillDoInPlace = true;
    return 0;
}

static OSStatus ALBeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return inDriver == gDriverRef ? 0 : kAudioHardwareBadObjectError;
}

static inline UInt64 RingIndex(Float64 sampleTime) {
    int64_t time = (int64_t)sampleTime;
    int64_t index = time % kRingFrames;
    return (UInt64)(index < 0 ? index + kRingFrames : index);
}

static OSStatus ALDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inStreamObjectID; (void)inClientID; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!ioMainBuffer || !inIOCycleInfo) return 0;
    Float32 *buffer = ioMainBuffer;

    if (inDeviceObjectID == kObjectID_SendDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        UInt64 start = RingIndex(inIOCycleInfo->mOutputTime.mSampleTime);
        for (UInt32 frame = 0; frame < inIOBufferFrameSize; frame++) {
            UInt64 index = (start + frame) & (kRingFrames - 1);
            const Float32 *source = buffer + (size_t)frame * kSendChannels;
            for (int slot = 0; slot < AL_MAX_SLOTS; slot++) {
                gRing[slot][index * 2] = source[slot * 2];
                gRing[slot][index * 2 + 1] = source[slot * 2 + 1];
            }
        }
        return 0;
    }

    if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        // The audio thread doesn't lock: the slot is a word, and a device that has just been removed reads silence.
        int slot = -1;
        for (int i = 0; i < AL_MAX_SLOTS; i++) {
            if (gInputs[i].used && gInputs[i].deviceID == inDeviceObjectID) { slot = gInputs[i].slot; break; }
        }
        if (slot < 0 || slot >= AL_MAX_SLOTS) {
            memset(buffer, 0, (size_t)inIOBufferFrameSize * kInputChannels * sizeof(Float32));
            return 0;
        }
        UInt64 start = RingIndex(inIOCycleInfo->mInputTime.mSampleTime);
        UInt32 first = (UInt32)(kRingFrames - start);
        if (first > inIOBufferFrameSize) first = inIOBufferFrameSize;
        memcpy(buffer, &gRing[slot][start * 2], (size_t)first * 2 * sizeof(Float32));
        if (first < inIOBufferFrameSize) {
            memcpy(buffer + first * 2, &gRing[slot][0], (size_t)(inIOBufferFrameSize - first) * 2 * sizeof(Float32));
        }
    }
    return 0;
}

static OSStatus ALEndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return inDriver == gDriverRef ? 0 : kAudioHardwareBadObjectError;
}

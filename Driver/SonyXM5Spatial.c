/*
 * SonyXM5Spatial.c — Lightweight Core Audio HAL AudioServerPlugIn.
 *
 * Exposes a single virtual 7.1 Surround audio device ("Sony XM5 Spatial (7.1)")
 * with 8 discrete output channels (L, R, C, LFE, Ls, Rs, Lrs, Rrs) and an 8-channel
 * zero-latency loopback input stream so SonyXM5.app can capture true discrete 7.1/5.1
 * surround audio from macOS apps and render it via Apple's HRTF + XM5 head tracking.
 */

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Accelerate/Accelerate.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

#define kPlugIn_BundleID            "com.ryanrodrigues.sonyxm5.spatial71.driver"
#define kDevice_UID                 "com.ryanrodrigues.sonyxm5.spatial71"
#define kDevice_ModelUID            "com.ryanrodrigues.sonyxm5.spatial71.model.v2"
#define kDevice_Name                "Sony XM5 Spatial (7.1)"
#define kDevice_Manufacturer        "SonyXM5"

#define kNumChannels                8U
#define kBytesPerSample             4U
#define kBytesPerFrame              (kNumChannels * kBytesPerSample)
#define kRingFrames                 65536U
#define kRingMask                   (kRingFrames - 1U)
#define kRingPeriodFrames           16384U

enum {
    kObjectID_PlugIn        = kAudioObjectPlugInObject, // 1
    kObjectID_Device        = 2,
    kObjectID_Stream_Input  = 3,
    kObjectID_Stream_Output = 4,
    kObjectID_Volume_Output = 5,
    kObjectID_Mute_Output   = 6,
};

static const Float64 kSupportedSampleRates[] = { 48000.0, 44100.0 };
static const UInt32  kSupportedSampleRateCount = 2;

static const char *kChannelNames[kNumChannels] = {
    "Front Left",
    "Front Right",
    "Center",
    "LFE",
    "Side Left",
    "Side Right",
    "Back Left",
    "Back Right"
};

// MARK: - Global Driver State

static AudioServerPlugInHostRef gHost = NULL;
static pthread_mutex_t          gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static os_unfair_lock           gRingLock = OS_UNFAIR_LOCK_INIT;

static Float64                  gSampleRate = 48000.0;
static UInt32                   gIOClientCount = 0;
static UInt64                   gAnchorHostTime = 0;
static Float64                  gHostTicksPerFrame = 0.0;
static UInt64                   gNumberTimeStamps = 0;

static Float32                  gMasterVolumeScalar = 1.0f;
static Boolean                  gMasterMuted = false;

static Float32                  gRingBuffer[kRingFrames * kNumChannels];
static int64_t                    gLastWriteEnd = 0;
static Boolean                  gHasWritten = false;

// Volume dB range: -60 dB to 0 dB
static const Float32            kVolumeMinDB = -60.0f;
static const Float32            kVolumeMaxDB = 0.0f;

static Float32 ScalarToDB(Float32 scalar) {
    if (scalar <= 0.0f) return kVolumeMinDB;
    if (scalar >= 1.0f) return kVolumeMaxDB;
    return kVolumeMinDB + scalar * (kVolumeMaxDB - kVolumeMinDB);
}

static Float32 DBToScalar(Float32 db) {
    if (db <= kVolumeMinDB) return 0.0f;
    if (db >= kVolumeMaxDB) return 1.0f;
    return (db - kVolumeMinDB) / (kVolumeMaxDB - kVolumeMinDB);
}

static void UpdateHostTicksPerFrame(Float64 sampleRate) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    Float64 hostFreq = ((Float64)tb.denom / (Float64)tb.numer) * 1.0e9;
    gHostTicksPerFrame = hostFreq / sampleRate;
}

static AudioStreamBasicDescription MakeFormat(Float64 sampleRate) {
    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = sampleRate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    desc.mBytesPerPacket   = kBytesPerFrame;
    desc.mFramesPerPacket  = 1;
    desc.mBytesPerFrame    = kBytesPerFrame;
    desc.mChannelsPerFrame = kNumChannels;
    desc.mBitsPerChannel   = 32;
    return desc;
}

// MARK: - COM Interface Forward Declarations

static HRESULT  Driver_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG    Driver_AddRef(void *inDriver);
static ULONG    Driver_Release(void *inDriver);
static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus Driver_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus Driver_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus Driver_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus Driver_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus Driver_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static Boolean  Driver_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus Driver_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus Driver_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus Driver_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus Driver_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus Driver_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus Driver_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus Driver_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus Driver_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus Driver_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus Driver_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus Driver_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    Driver_QueryInterface,
    Driver_AddRef,
    Driver_Release,
    Driver_Initialize,
    Driver_CreateDevice,
    Driver_DestroyDevice,
    Driver_AddDeviceClient,
    Driver_RemoveDeviceClient,
    Driver_PerformDeviceConfigurationChange,
    Driver_AbortDeviceConfigurationChange,
    Driver_HasProperty,
    Driver_IsPropertySettable,
    Driver_GetPropertyDataSize,
    Driver_GetPropertyData,
    Driver_SetPropertyData,
    Driver_StartIO,
    Driver_StopIO,
    Driver_GetZeroTimeStamp,
    Driver_WillDoIOOperation,
    Driver_BeginIOOperation,
    Driver_DoIOOperation,
    Driver_EndIOOperation,
};

static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef        gDriverRef = &gDriverInterfacePtr;
static _Atomic ULONG                     gRefCount = 0;

// MARK: - Factory Entry Point

void *SonyXM5SpatialFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        Driver_AddRef(gDriverRef);
        return gDriverRef;
    }
    return NULL;
}

static HRESULT Driver_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    (void)inDriver;
    if (outInterface == NULL) return kAudioHardwareIllegalOperationError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    Boolean match = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (match) {
        Driver_AddRef(gDriverRef);
        *outInterface = gDriverRef;
        return kAudioHardwareNoError;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG Driver_AddRef(void *inDriver) {
    (void)inDriver;
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG Driver_Release(void *inDriver) {
    (void)inDriver;
    ULONG prev = atomic_fetch_sub(&gRefCount, 1);
    return prev > 0 ? prev - 1 : 0;
}

static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    gHost = inHost;
    UpdateHostTicksPerFrame(gSampleRate);
    memset(gRingBuffer, 0, sizeof(gRingBuffer));
    return kAudioHardwareNoError;
}

static OSStatus Driver_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Driver_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return kAudioHardwareNoError;
}

static OSStatus Driver_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return kAudioHardwareNoError;
}

static OSStatus Driver_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeInfo;
    pthread_mutex_lock(&gStateMutex);
    Float64 newRate = (Float64)inChangeAction;
    if (newRate == 48000.0 || newRate == 44100.0) {
        gSampleRate = newRate;
        UpdateHostTicksPerFrame(gSampleRate);
        gAnchorHostTime = mach_absolute_time();
        gNumberTimeStamps = 0;
        os_unfair_lock_lock(&gRingLock);
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        gHasWritten = false;
        gLastWriteEnd = 0;
        os_unfair_lock_unlock(&gRingLock);
    }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus Driver_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

// MARK: - Property Dispatch: PlugIn

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress *addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
            return true;
        default:
            return false;
    }
}

static OSStatus PlugIn_GetPropertyDataSize(const AudioObjectPropertyAddress *addr, UInt32 *outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID); return noErr;
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
            *outSize = sizeof(AudioObjectID); return noErr;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
            *outSize = sizeof(CFStringRef); return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PlugIn_GetPropertyData(const AudioObjectPropertyAddress *addr, UInt32 inQualifierSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioPlugInClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID *)outData = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR(kDevice_Manufacturer);
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            if (inQualifierSize < sizeof(CFStringRef) || inQualifierData == NULL) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)inQualifierData;
            *(AudioObjectID *)outData = (uid && CFEqual(uid, CFSTR(kDevice_UID))) ? kObjectID_Device : kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        }
        case kAudioPlugInPropertyResourceBundle:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR("");
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - Property Dispatch: Device

static Boolean Device_HasProperty(const AudioObjectPropertyAddress *addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyElementName:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
            return true;
        default:
            return false;
    }
}

static OSStatus Device_GetPropertyDataSize(const AudioObjectPropertyAddress *addr, UInt32 *outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID); return noErr;
        case kAudioObjectPropertyOwner:
            *outSize = sizeof(AudioObjectID); return noErr;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyElementName:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            *outSize = sizeof(CFStringRef); return noErr;
        case kAudioObjectPropertyOwnedObjects:
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                *outSize = sizeof(AudioObjectID);
            } else if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                *outSize = 3 * sizeof(AudioObjectID);
            } else {
                *outSize = 4 * sizeof(AudioObjectID);
            }
            return noErr;
        case kAudioDevicePropertyStreams:
            if (addr->mScope == kAudioObjectPropertyScopeInput || addr->mScope == kAudioObjectPropertyScopeOutput) {
                *outSize = sizeof(AudioObjectID);
            } else {
                *outSize = 2 * sizeof(AudioObjectID);
            }
            return noErr;
        case kAudioObjectPropertyControlList:
            *outSize = 2 * sizeof(AudioObjectID); return noErr;
        case kAudioDevicePropertyRelatedDevices:
            *outSize = sizeof(AudioObjectID); return noErr;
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
            *outSize = sizeof(UInt32); return noErr;
        case kAudioDevicePropertyNominalSampleRate:
            *outSize = sizeof(Float64); return noErr;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outSize = kSupportedSampleRateCount * sizeof(AudioValueRange); return noErr;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outSize = 2 * sizeof(UInt32); return noErr;
        case kAudioDevicePropertyPreferredChannelLayout:
            *outSize = offsetof(AudioChannelLayout, mChannelDescriptions); return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyData(const AudioObjectPropertyAddress *addr, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            *(AudioClassID *)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyClass:
            *(AudioClassID *)outData = kAudioDeviceClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
            *(AudioObjectID *)outData = kObjectID_PlugIn;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        case kAudioObjectPropertyName:
            *(CFStringRef *)outData = CFSTR(kDevice_Name);
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        case kAudioObjectPropertyManufacturer:
            *(CFStringRef *)outData = CFSTR(kDevice_Manufacturer);
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        case kAudioObjectPropertyElementName: {
            if (addr->mElement >= 1 && addr->mElement <= kNumChannels) {
                *(CFStringRef *)outData = CFStringCreateWithCString(NULL, kChannelNames[addr->mElement - 1], kCFStringEncodingUTF8);
            } else {
                *(CFStringRef *)outData = CFSTR("");
            }
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        }
        case kAudioDevicePropertyDeviceUID:
            *(CFStringRef *)outData = CFSTR(kDevice_UID);
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        case kAudioDevicePropertyModelUID:
            *(CFStringRef *)outData = CFSTR(kDevice_ModelUID);
            *outDataSize = sizeof(CFStringRef);
            return noErr;
        case kAudioDevicePropertyTransportType:
            *(UInt32 *)outData = kAudioDeviceTransportTypeVirtual;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyRelatedDevices:
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        case kAudioDevicePropertyClockDomain:
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyDeviceIsAlive:
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyDeviceIsRunning:
            pthread_mutex_lock(&gStateMutex);
            *(UInt32 *)outData = (gIOClientCount > 0) ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            *(UInt32 *)outData = (addr->mScope == kAudioObjectPropertyScopeOutput || addr->mScope == kAudioObjectPropertyScopeInput) ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyLatency:
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertySafetyOffset:
            *(UInt32 *)outData = 64;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyIsHidden:
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyZeroTimeStampPeriod:
            *(UInt32 *)outData = kRingPeriodFrames;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioDevicePropertyNominalSampleRate:
            pthread_mutex_lock(&gStateMutex);
            *(Float64 *)outData = gSampleRate;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(Float64);
            return noErr;
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            UInt32 count = inDataSize / sizeof(AudioValueRange);
            if (count > kSupportedSampleRateCount) count = kSupportedSampleRateCount;
            AudioValueRange *ranges = (AudioValueRange *)outData;
            for (UInt32 i = 0; i < count; ++i) {
                ranges[i].mMinimum = kSupportedSampleRates[i];
                ranges[i].mMaximum = kSupportedSampleRates[i];
            }
            *outDataSize = count * sizeof(AudioValueRange);
            return noErr;
        }
        case kAudioObjectPropertyOwnedObjects: {
            AudioObjectID *ids = (AudioObjectID *)outData;
            UInt32 cap = inDataSize / sizeof(AudioObjectID);
            UInt32 n = 0;
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                if (n < cap) ids[n++] = kObjectID_Stream_Input;
            } else if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                if (n < cap) ids[n++] = kObjectID_Stream_Output;
                if (n < cap) ids[n++] = kObjectID_Volume_Output;
                if (n < cap) ids[n++] = kObjectID_Mute_Output;
            } else {
                if (n < cap) ids[n++] = kObjectID_Stream_Input;
                if (n < cap) ids[n++] = kObjectID_Stream_Output;
                if (n < cap) ids[n++] = kObjectID_Volume_Output;
                if (n < cap) ids[n++] = kObjectID_Mute_Output;
            }
            *outDataSize = n * sizeof(AudioObjectID);
            return noErr;
        }
        case kAudioDevicePropertyStreams: {
            AudioObjectID *ids = (AudioObjectID *)outData;
            UInt32 cap = inDataSize / sizeof(AudioObjectID);
            UInt32 n = 0;
            if (addr->mScope == kAudioObjectPropertyScopeInput) {
                if (n < cap) ids[n++] = kObjectID_Stream_Input;
            } else if (addr->mScope == kAudioObjectPropertyScopeOutput) {
                if (n < cap) ids[n++] = kObjectID_Stream_Output;
            } else {
                if (n < cap) ids[n++] = kObjectID_Stream_Input;
                if (n < cap) ids[n++] = kObjectID_Stream_Output;
            }
            *outDataSize = n * sizeof(AudioObjectID);
            return noErr;
        }
        case kAudioObjectPropertyControlList: {
            AudioObjectID *ids = (AudioObjectID *)outData;
            UInt32 cap = inDataSize / sizeof(AudioObjectID);
            UInt32 n = 0;
            if (n < cap) ids[n++] = kObjectID_Volume_Output;
            if (n < cap) ids[n++] = kObjectID_Mute_Output;
            *outDataSize = n * sizeof(AudioObjectID);
            return noErr;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            ((UInt32 *)outData)[0] = 1;
            ((UInt32 *)outData)[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return noErr;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 needed = offsetof(AudioChannelLayout, mChannelDescriptions);
            if (inDataSize < needed) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout *layout = (AudioChannelLayout *)outData;
            memset(layout, 0, needed);
            // Standard macOS 7.1 Surround: L, R, C, LFE, Ls, Rs, Rls, Rrs
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_AudioUnit_7_1;
            layout->mChannelBitmap = 0;
            layout->mNumberChannelDescriptions = 0;
            *outDataSize = needed;
            return noErr;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - Property Dispatch: Stream

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress *addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static OSStatus Stream_GetPropertyDataSize(const AudioObjectPropertyAddress *addr, UInt32 *outSize) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID); return noErr;
        case kAudioObjectPropertyOwner:
            *outSize = sizeof(AudioObjectID); return noErr;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outSize = sizeof(UInt32); return noErr;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outSize = sizeof(AudioStreamBasicDescription); return noErr;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outSize = kSupportedSampleRateCount * sizeof(AudioStreamRangedDescription); return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyData(AudioObjectID streamID, const AudioObjectPropertyAddress *addr, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    Boolean isInput = (streamID == kObjectID_Stream_Input);
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            *(AudioClassID *)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyClass:
            *(AudioClassID *)outData = kAudioStreamClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        case kAudioStreamPropertyIsActive:
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioStreamPropertyDirection:
            *(UInt32 *)outData = isInput ? 1 : 0; // 1 = input, 0 = output
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioStreamPropertyTerminalType:
            *(UInt32 *)outData = isInput ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioStreamPropertyStartingChannel:
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioStreamPropertyLatency:
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return noErr;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            pthread_mutex_lock(&gStateMutex);
            *(AudioStreamBasicDescription *)outData = MakeFormat(gSampleRate);
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return noErr;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            UInt32 count = inDataSize / sizeof(AudioStreamRangedDescription);
            if (count > kSupportedSampleRateCount) count = kSupportedSampleRateCount;
            AudioStreamRangedDescription *descs = (AudioStreamRangedDescription *)outData;
            for (UInt32 i = 0; i < count; ++i) {
                descs[i].mFormat = MakeFormat(kSupportedSampleRates[i]);
                descs[i].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                descs[i].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
            }
            *outDataSize = count * sizeof(AudioStreamRangedDescription);
            return noErr;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - Property Dispatch: Controls (Master Volume & Mute)

static Boolean Control_HasProperty(AudioObjectID objID, const AudioObjectPropertyAddress *addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
            return true;
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return objID == kObjectID_Volume_Output;
        case kAudioBooleanControlPropertyValue:
            return objID == kObjectID_Mute_Output;
        default:
            return false;
    }
}

static OSStatus Control_GetPropertyDataSize(AudioObjectID objID, const AudioObjectPropertyAddress *addr, UInt32 *outSize) {
    (void)objID;
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outSize = sizeof(AudioClassID); return noErr;
        case kAudioObjectPropertyOwner:
            *outSize = sizeof(AudioObjectID); return noErr;
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            *outSize = sizeof(UInt32); return noErr;
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            *outSize = sizeof(Float32); return noErr;
        case kAudioLevelControlPropertyDecibelRange:
            *outSize = sizeof(AudioValueRange); return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Control_GetPropertyData(AudioObjectID objID, const AudioObjectPropertyAddress *addr, UInt32 *outDataSize, void *outData) {
    Boolean isVol = (objID == kObjectID_Volume_Output);
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
            *(AudioClassID *)outData = isVol ? kAudioLevelControlClassID : kAudioBooleanControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyClass:
            *(AudioClassID *)outData = isVol ? kAudioVolumeControlClassID : kAudioMuteControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return noErr;
        case kAudioObjectPropertyOwner:
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return noErr;
        case kAudioControlPropertyScope:
            *(AudioObjectPropertyScope *)outData = kAudioObjectPropertyScopeOutput;
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return noErr;
        case kAudioControlPropertyElement:
            *(AudioObjectPropertyElement *)outData = kAudioObjectPropertyElementMain;
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return noErr;
        case kAudioLevelControlPropertyScalarValue:
            pthread_mutex_lock(&gStateMutex);
            *(Float32 *)outData = gMasterVolumeScalar;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(Float32);
            return noErr;
        case kAudioLevelControlPropertyDecibelValue:
            pthread_mutex_lock(&gStateMutex);
            *(Float32 *)outData = ScalarToDB(gMasterVolumeScalar);
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(Float32);
            return noErr;
        case kAudioLevelControlPropertyDecibelRange: {
            AudioValueRange *r = (AudioValueRange *)outData;
            r->mMinimum = kVolumeMinDB;
            r->mMaximum = kVolumeMaxDB;
            *outDataSize = sizeof(AudioValueRange);
            return noErr;
        }
        case kAudioLevelControlPropertyConvertScalarToDecibels:
            *(Float32 *)outData = ScalarToDB(*(Float32 *)outData);
            *outDataSize = sizeof(Float32);
            return noErr;
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            *(Float32 *)outData = DBToScalar(*(Float32 *)outData);
            *outDataSize = sizeof(Float32);
            return noErr;
        case kAudioBooleanControlPropertyValue:
            pthread_mutex_lock(&gStateMutex);
            *(UInt32 *)outData = gMasterMuted ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(UInt32);
            return noErr;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - Top-Level Property Methods

static Boolean Driver_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress) {
    (void)inDriver; (void)inClientProcessID;
    switch (inObjectID) {
        case kObjectID_PlugIn:        return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:        return Device_HasProperty(inAddress);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output: return Stream_HasProperty(inAddress);
        case kObjectID_Volume_Output:
        case kObjectID_Mute_Output:   return Control_HasProperty(inObjectID, inAddress);
        default: return false;
    }
}

static OSStatus Driver_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    (void)inDriver; (void)inClientProcessID;
    *outIsSettable = false;
    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        *outIsSettable = true;
    } else if ((inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) &&
               (inAddress->mSelector == kAudioStreamPropertyVirtualFormat || inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Volume_Output &&
               (inAddress->mSelector == kAudioLevelControlPropertyScalarValue || inAddress->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Mute_Output && inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        *outIsSettable = true;
    }
    return noErr;
}

static OSStatus Driver_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    switch (inObjectID) {
        case kObjectID_PlugIn:        return PlugIn_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Device:        return Device_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output: return Stream_GetPropertyDataSize(inAddress, outDataSize);
        case kObjectID_Volume_Output:
        case kObjectID_Mute_Output:   return Control_GetPropertyDataSize(inObjectID, inAddress, outDataSize);
        default: return kAudioHardwareBadObjectError;
    }
}

static OSStatus Driver_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)inDriver; (void)inClientProcessID;
    switch (inObjectID) {
        case kObjectID_PlugIn:        return PlugIn_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kObjectID_Device:        return Device_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output: return Stream_GetPropertyData(inObjectID, inAddress, inDataSize, outDataSize, outData);
        case kObjectID_Volume_Output:
        case kObjectID_Mute_Output:   return Control_GetPropertyData(inObjectID, inAddress, outDataSize, outData);
        default: return kAudioHardwareBadObjectError;
    }
}

static OSStatus Driver_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 rate = *(const Float64 *)inData;
        if (rate != 48000.0 && rate != 44100.0) return kAudioHardwareIllegalOperationError;
        if (gHost) {
            gHost->RequestDeviceConfigurationChange(gHost, kObjectID_Device, (UInt64)rate, NULL);
        }
        return noErr;
    }

    if ((inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) &&
        (inAddress->mSelector == kAudioStreamPropertyVirtualFormat || inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *desc = (const AudioStreamBasicDescription *)inData;
        if (desc->mChannelsPerFrame != kNumChannels) return kAudioHardwareIllegalOperationError;
        if (desc->mSampleRate != 48000.0 && desc->mSampleRate != 44100.0) return kAudioHardwareIllegalOperationError;
        if (gHost && desc->mSampleRate != gSampleRate) {
            gHost->RequestDeviceConfigurationChange(gHost, kObjectID_Device, (UInt64)desc->mSampleRate, NULL);
        }
        return noErr;
    }

    if (inObjectID == kObjectID_Volume_Output) {
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 val = *(const Float32 *)inData;
        pthread_mutex_lock(&gStateMutex);
        if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
            gMasterVolumeScalar = fminf(fmaxf(val, 0.0f), 1.0f);
        } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
            gMasterVolumeScalar = DBToScalar(val);
        } else {
            pthread_mutex_unlock(&gStateMutex);
            return kAudioHardwareUnknownPropertyError;
        }
        pthread_mutex_unlock(&gStateMutex);
        if (gHost) {
            AudioObjectPropertyAddress changed[2] = {
                { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
            };
            gHost->PropertiesChanged(gHost, kObjectID_Volume_Output, 2, changed);
        }
        return noErr;
    }

    if (inObjectID == kObjectID_Mute_Output && inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        pthread_mutex_lock(&gStateMutex);
        gMasterMuted = (*(const UInt32 *)inData) != 0;
        pthread_mutex_unlock(&gStateMutex);
        if (gHost) {
            AudioObjectPropertyAddress changed = {
                kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            gHost->PropertiesChanged(gHost, kObjectID_Mute_Output, 1, &changed);
        }
        return noErr;
    }

    return kAudioHardwareUnknownPropertyError;
}

// MARK: - IO Operations

static OSStatus Driver_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount == 0) {
        gAnchorHostTime = mach_absolute_time();
        gNumberTimeStamps = 0;
        os_unfair_lock_lock(&gRingLock);
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        gHasWritten = false;
        gLastWriteEnd = 0;
        os_unfair_lock_unlock(&gRingLock);
    }
    gIOClientCount++;
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus Driver_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount > 0) gIOClientCount--;
    if (gIOClientCount == 0) {
        os_unfair_lock_lock(&gRingLock);
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
        gHasWritten = false;
        gLastWriteEnd = 0;
        os_unfair_lock_unlock(&gRingLock);
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus Driver_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kRingPeriodFrames;
    if (ticksPerRing <= 0.0) {
        *outSampleTime = 0;
        *outHostTime = now;
        *outSeed = 1;
        return noErr;
    }
    UInt64 elapsed = (now >= gAnchorHostTime) ? (now - gAnchorHostTime) : 0;
    UInt64 periods = (UInt64)((Float64)elapsed / ticksPerRing);
    *outSampleTime = (Float64)(periods * kRingPeriodFrames);
    *outHostTime   = gAnchorHostTime + (UInt64)((Float64)periods * ticksPerRing);
    *outSeed       = 1;
    return noErr;
}

static OSStatus Driver_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    switch (inOperationID) {
        case kAudioServerPlugInIOOperationWriteMix:
        case kAudioServerPlugInIOOperationReadInput:
            *outWillDo = true;
            *outWillDoInPlace = true;
            break;
        default:
            *outWillDo = false;
            *outWillDoInPlace = true;
            break;
    }
    return noErr;
}

static OSStatus Driver_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}

static OSStatus Driver_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inDriver; (void)inDeviceObjectID; (void)inStreamObjectID; (void)inClientID; (void)ioSecondaryBuffer;
    if (!ioMainBuffer || inIOBufferFrameSize == 0) return noErr;

    Float32 *buf = (Float32 *)ioMainBuffer;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        int64_t startFrame = (int64_t)inIOCycleInfo->mOutputTime.mSampleTime;
        // Loopback stays at unity gain (1.0) when unmuted; SonyXM5.app mirrors the virtual
        // device's volume slider directly onto the WH-1000XM5 hardware output to prevent
        // double attenuation and preserve full 32-bit float dynamic range.
        Float32 gain = gMasterMuted ? 0.0f : 1.0f;

        os_unfair_lock_lock(&gRingLock);
        // Zero any gap between previous write and current write so stopped audio never replays.
        if (gHasWritten && startFrame > gLastWriteEnd) {
            int64_t gap = startFrame - gLastWriteEnd;
            if (gap >= (int64_t)kRingFrames) {
                memset(gRingBuffer, 0, sizeof(gRingBuffer));
            } else {
                UInt32 pos = (UInt32)(gLastWriteEnd & kRingMask);
                UInt32 first = (UInt32)gap;
                if (pos + first > kRingFrames) first = kRingFrames - pos;
                memset(&gRingBuffer[pos * kNumChannels], 0, first * kBytesPerFrame);
                if (first < (UInt32)gap) {
                    memset(&gRingBuffer[0], 0, ((UInt32)gap - first) * kBytesPerFrame);
                }
            }
        }

        UInt32 writePos = (UInt32)(startFrame & kRingMask);
        UInt32 first = inIOBufferFrameSize;
        if (writePos + first > kRingFrames) first = kRingFrames - writePos;
        UInt32 second = inIOBufferFrameSize - first;

        if (gain == 0.0f) {
            memset(&gRingBuffer[writePos * kNumChannels], 0, first * kBytesPerFrame);
            if (second > 0) memset(&gRingBuffer[0], 0, second * kBytesPerFrame);
        } else if (gain == 1.0f) {
            memcpy(&gRingBuffer[writePos * kNumChannels], buf, first * kBytesPerFrame);
            if (second > 0) memcpy(&gRingBuffer[0], &buf[first * kNumChannels], second * kBytesPerFrame);
        } else {
            vDSP_vsmul(buf, 1, &gain, &gRingBuffer[writePos * kNumChannels], 1, first * kNumChannels);
            if (second > 0) {
                vDSP_vsmul(&buf[first * kNumChannels], 1, &gain, &gRingBuffer[0], 1, second * kNumChannels);
            }
        }
        gLastWriteEnd = startFrame + (int64_t)inIOBufferFrameSize;
        gHasWritten = true;
        os_unfair_lock_unlock(&gRingLock);
        return noErr;
    }

    if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        int64_t startFrame = (int64_t)inIOCycleInfo->mInputTime.mSampleTime;

        os_unfair_lock_lock(&gRingLock);
        // If no recent writer has reached this sample time (or writer stopped), output silence.
        if (!gHasWritten || startFrame >= gLastWriteEnd || (gLastWriteEnd - startFrame) > (int64_t)kRingFrames) {
            os_unfair_lock_unlock(&gRingLock);
            memset(buf, 0, inIOBufferFrameSize * kBytesPerFrame);
            return noErr;
        }

        UInt32 available = inIOBufferFrameSize;
        if (startFrame + (int64_t)available > gLastWriteEnd) {
            available = (UInt32)(gLastWriteEnd - startFrame);
        }

        UInt32 readPos = (UInt32)(startFrame & kRingMask);
        UInt32 first = available;
        if (readPos + first > kRingFrames) first = kRingFrames - readPos;
        UInt32 second = available - first;

        memcpy(buf, &gRingBuffer[readPos * kNumChannels], first * kBytesPerFrame);
        if (second > 0) {
            memcpy(&buf[first * kNumChannels], &gRingBuffer[0], second * kBytesPerFrame);
        }
        if (available < inIOBufferFrameSize) {
            memset(&buf[available * kNumChannels], 0, (inIOBufferFrameSize - available) * kBytesPerFrame);
        }
        os_unfair_lock_unlock(&gRingLock);
        return noErr;
    }

    return noErr;
}

static OSStatus Driver_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}
